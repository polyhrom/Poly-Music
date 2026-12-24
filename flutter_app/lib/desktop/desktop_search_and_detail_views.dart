import 'dart:async';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';
import '../poly_liquid_loader.dart' show PolyLiquidLoader;

import '../album_page.dart'
    show
        AlbumData,
        fetchCatalogAlbum,
        fetchTrackAlbum,
        peekCachedCatalogAlbum,
        peekCachedTrackAlbum;
import '../api.dart' show Api;
import '../art.dart' show artImage, sanitizeRemoteArtUrl;
import '../artist_page.dart'
    show compactCount, findArtist, showTrackMenu;
import '../audio.dart' show PolyAudioHandler;
import '../client_album_resolver.dart'
    show ArtistAlbumSummary, fetchArtistAlbums;
import '../confirm_dialog.dart' show showPolyConfirmDialog;
import '../flow_surface.dart' show FlowTextVeil, FlowTrackRowHighlight;
import '../history.dart' show historyVersion, listenHistory;
import '../i18n.dart' show appLang, tr;
import '../library_page.dart' show playlistsVersion;
import '../search_source_preset.dart'
    show
        activeSearchSource,
        customSearchPreset,
        ensureSearchSourcePrefsLoaded,
        fetchArtistServerFallback,
        isSearchSourcePrefsLoaded,
        kCustomSearchSourceId,
        loadArtistWithServerFallback,
        normalizeArtistSource,
        normalizeSearchSourceId,
        searchWithSelectedSource,
        setActiveSearchSource,
        showCustomSearchPresetSheet;
import '../search_source_wheel.dart'
    show SearchSourceOption, SearchSourceWheelPicker;
import '../lyric_hit.dart' show findLyricHit;
import '../main.dart'
    show
        audio,
        friendlyError,
        peekAmbientCoverGlow,
        resolveAmbientCoverGlow;
import '../offline_manager.dart' show OfflineManager;
import '../player_extras.dart' show favoritesVersion;
import '../profile_page.dart' show profileVersion;
import '../search_extras.dart' show LyricHitCard, SearchSpotlightCard;
import '../settings_page.dart' show incognitoOn, tick;
import '../shared_playlist_page.dart' show tracksWordShare;
import '../smart_wave.dart' show toggleTrackFavoriteWithWave;
import '../social.dart' show parseProfileUser;
import '../src/rust/api/core.dart'
    show Artist, Track, trackFromLink;
import '../src/rust/api/library.dart'
    show
        addTracksToPlaylist,
        createPlaylist,
        favorites,
        followed,
        forgetSearch,
        playlists,
        rememberSearch,
        searchHistory;
import '../sync.dart' show scheduleSync, syncVersion, toggleArtistFollowWithServer;
import '../ws_client.dart' show WsClient;
import 'desktop_motion.dart' show DesktopCarousel, DesktopCascadeItem;
import 'desktop_theme_tokens.dart';

PolyAudioHandler? _safeAudio() {
  try {
    return audio;
  } catch (_) {
    return null;
  }
}

bool _isWidgetTest() =>
    WidgetsBinding.instance.runtimeType.toString().contains('Test');

bool _canLoadArtUrl(String? url) {
  if (url == null || url.isEmpty || _isWidgetTest()) return false;
  if (sanitizeRemoteArtUrl(url) != null) return true;
  return url.startsWith('file://');
}

String _fmtSec(double sec) {
  final total = sec.round();
  if (total <= 0) return '';
  return '${total ~/ 60}:${(total % 60).toString().padLeft(2, '0')}';
}

String _formatTotalDuration(List<Track> list) {
  final totalSec = list
      .fold<double>(
        0.0,
        (sum, t) => sum + (t.durationSec > 0 ? t.durationSec : 0.0),
      )
      .round();
  if (totalSec <= 0) return '';
  final totalMin = (totalSec / 60).round();
  final h = totalMin ~/ 60;
  final m = totalMin % 60;
  if (h > 0) {
    return appLang.value == 'ru' ? '$h ч $m мин' : '$h h $m min';
  }
  return appLang.value == 'ru' ? '$m мин' : '$m min';
}

/// Shared audio playback state and optimistic track-favorites synchronization
/// used by desktop search, artist, shared playlist, and album views.
mixin _TrackAudioFavoritesMixin<T extends StatefulWidget> on State<T> {
  Set<String> _likedKeys = const {};
  String? _playingUrl;
  String? _playingKey;
  bool _isPlaying = false;
  StreamSubscription<MediaItem?>? _mediaSub;
  StreamSubscription<bool>? _playSub;

  void _initTrackAudioAndFavs() {
    favoritesVersion.addListener(_loadLikedKeys);
    _syncAudioState();
    _hookAudio();
    unawaited(_loadLikedKeys());
  }

  void _disposeTrackAudioAndFavs() {
    favoritesVersion.removeListener(_loadLikedKeys);
    _mediaSub?.cancel();
    _playSub?.cancel();
  }

  void _syncAudioState() {
    final h = _safeAudio();
    final cur = h?.current;
    _playingUrl = cur?.url;
    _playingKey = (cur != null && cur.source.isNotEmpty && cur.id.isNotEmpty)
        ? '${cur.source}:${cur.id}'
        : null;
    _isPlaying = h?.player.playing ?? false;
  }

  void _hookAudio() {
    final h = _safeAudio();
    if (h == null) return;
    _mediaSub = h.mediaItem.listen((_) {
      if (mounted) setState(_syncAudioState);
    });
    _playSub = h.player.playingStream.listen((_) {
      if (mounted) setState(_syncAudioState);
    });
  }

  Future<void> _loadLikedKeys() async {
    try {
      final favs = await favorites();
      if (mounted) {
        setState(() {
          _likedKeys = {for (final t in favs) '${t.source}:${t.id}'};
        });
      }
    } catch (_) {}
  }

  bool _isTrackCurrent(Track t) {
    if (_playingUrl != null && _playingUrl == t.url) return true;
    if (_playingKey != null &&
        t.source.isNotEmpty &&
        t.id.isNotEmpty &&
        _playingKey == '${t.source}:${t.id}') {
      return true;
    }
    return false;
  }

  bool _isTrackPlaying(Track t) => _isTrackCurrent(t) && _isPlaying;

  bool _isTrackLiked(Track t) => _likedKeys.contains('${t.source}:${t.id}');

  void _playListAt(List<Track> list, int idx) {
    tick();
    _safeAudio()?.playList(list, idx);
  }

  void _togglePlayOrStart(List<Track> list, int idx) {
    tick();
    final h = _safeAudio();
    if (h == null) return;
    final t = list[idx];
    if (_isTrackCurrent(t)) {
      _isPlaying ? h.pause() : h.play();
    } else {
      h.playList(list, idx);
    }
  }

  Future<void> _toggleFav(Track t) async {
    tick();
    final key = '${t.source}:${t.id}';
    final was = _likedKeys.contains(key);
    setState(() {
      _likedKeys = Set<String>.of(_likedKeys);
      if (was) {
        _likedKeys.remove(key);
      } else {
        _likedKeys.add(key);
      }
    });
    try {
      final res = await toggleTrackFavoriteWithWave(t);
      favoritesVersion.value++;
      if (res) {
        unawaited(OfflineManager.instance.onTrackAddedToFavorites(t));
      }
      if (mounted) {
        setState(() {
          _likedKeys = Set<String>.of(_likedKeys);
          if (res) {
            _likedKeys.add(key);
          } else {
            _likedKeys.remove(key);
          }
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _likedKeys = Set<String>.of(_likedKeys);
          if (was) {
            _likedKeys.add(key);
          } else {
            _likedKeys.remove(key);
          }
        });
      }
    }
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// DesktopSearchView (`V.search`)
// ═══════════════════════════════════════════════════════════════════════════

class DesktopSearchView extends StatefulWidget {
  const DesktopSearchView({
    super.key,
    required this.nav,
    required this.submitSeq,
    required this.onClearSearch,
  });

  final DesktopNavController nav;
  final int submitSeq;
  final VoidCallback onClearSearch;

  @override
  State<DesktopSearchView> createState() => _DesktopSearchViewState();
}

class _DesktopSearchViewState extends State<DesktopSearchView>
    with _TrackAudioFavoritesMixin<DesktopSearchView> {
  String _source = activeSearchSource.value;
  String _lastQuery = '';
  int _lastSubmitSeq = -1;
  int _searchSeq = 0;
  int? _lastResultCount;
  String _lastAutoNavQuery = '';
  DateTime _lastAutoNavAt = DateTime.fromMillisecondsSinceEpoch(0);

  List<Track> _recentTracks = const [];
  List<String> _recentQueries = const [];
  List<Map<String, dynamic>> _activeFriends = const [];

  Future<List<Track>>? _resultsFuture;
  Future<(Artist, String)?>? _artistFuture;
  Future<(Track, String)?>? _lyricFuture;

  @override
  void initState() {
    super.initState();
    _lastQuery = widget.nav.searchQuery.trim();
    _lastSubmitSeq = widget.submitSeq;

    widget.nav.addListener(_onNavChanged);
    historyVersion.addListener(_loadIdleData);
    syncVersion.addListener(_onRemoteSearchSync);
    profileVersion.addListener(_onRemoteFriendsChanged);
    customSearchPreset.addListener(_onPresetChanged);
    activeSearchSource.addListener(_onActiveSourceChanged);
    _initTrackAudioAndFavs();
    unawaited(_loadIdleData());
    if (isSearchSourcePrefsLoaded) {
      if (_lastQuery.isNotEmpty) {
        _runSearch(_lastQuery);
      }
    } else {
      unawaited(ensureSearchSourcePrefsLoaded().then((_) {
        if (!mounted) return;
        final next = activeSearchSource.value;
        if (_source != next) {
          setState(() => _source = next);
        }
        if (_lastQuery.isNotEmpty) {
          _runSearch(_lastQuery);
        }
      }));
    }
  }

  @override
  void didUpdateWidget(covariant DesktopSearchView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.nav != widget.nav) {
      oldWidget.nav.removeListener(_onNavChanged);
      widget.nav.addListener(_onNavChanged);
    }
    final q = widget.nav.searchQuery.trim();
    final submitChanged = widget.submitSeq != _lastSubmitSeq;
    if (q != _lastQuery || submitChanged) {
      final duplicateSubmit = q == _lastQuery &&
          submitChanged &&
          q.isNotEmpty &&
          q == _lastAutoNavQuery &&
          DateTime.now().difference(_lastAutoNavAt) <
              const Duration(milliseconds: 250);
      _lastQuery = q;
      _lastSubmitSeq = widget.submitSeq;
      if (duplicateSubmit) return;
      if (q.isEmpty) {
        _searchSeq++;
        setState(() {
          _lastResultCount = null;
          _resultsFuture = null;
          _artistFuture = null;
          _lyricFuture = null;
        });
        unawaited(_loadIdleData());
      } else {
        _runSearch(q);
      }
    }
  }

  @override
  void dispose() {
    widget.nav.removeListener(_onNavChanged);
    historyVersion.removeListener(_loadIdleData);
    syncVersion.removeListener(_onRemoteSearchSync);
    profileVersion.removeListener(_onRemoteFriendsChanged);
    customSearchPreset.removeListener(_onPresetChanged);
    activeSearchSource.removeListener(_onActiveSourceChanged);
    _disposeTrackAudioAndFavs();
    super.dispose();
  }

  void _onRemoteSearchSync() {
    if (!mounted) return;
    unawaited(_reloadRecentQueries());
  }

  Future<void> _reloadRecentQueries() async {
    try {
      final queries = await searchHistory().catchError((_) => <String>[]);
      if (mounted) {
        setState(() => _recentQueries = queries);
      }
    } catch (_) {}
  }

  void _onRemoteFriendsChanged() {
    if (!mounted || !Api.instance.signedIn || _isWidgetTest()) return;
    unawaited(_loadFriends());
  }

  void _onNavChanged() {
    if (!mounted) return;
    final q = widget.nav.searchQuery.trim();
    if (q != _lastQuery) {
      _lastQuery = q;
      if (q.isEmpty) {
        _searchSeq++;
        setState(() {
          _lastResultCount = null;
          _resultsFuture = null;
          _artistFuture = null;
          _lyricFuture = null;
        });
        unawaited(_loadIdleData());
      } else {
        _lastAutoNavQuery = q;
        _lastAutoNavAt = DateTime.now();
        _runSearch(q);
      }
    }
  }

  Future<void> _loadIdleData() async {
    try {
      final hist = await listenHistory().catchError((_) => <(Track, DateTime)>[]);
      final seen = <String>{};
      final rec = <Track>[];
      for (final (t, _) in hist) {
        if (seen.add('${t.source}:${t.id}')) {
          rec.add(t);
          if (rec.length >= 8) break;
        }
      }
      final queries = await searchHistory().catchError((_) => <String>[]);
      if (mounted) {
        setState(() {
          _recentTracks = rec;
          _recentQueries = queries;
        });
      }
    } catch (_) {}

    if (Api.instance.signedIn && !_isWidgetTest()) {
      unawaited(_loadFriends());
    }
  }

  Future<void> _loadFriends() async {
    void applyFriends(Map<String, dynamic>? r) {
      if (r == null || !mounted) return;
      final list = (r['friends'] as List? ?? const [])
          .whereType<Map>()
          .map((e) => Map<String, dynamic>.from(e))
          .where((f) {
            final act = f['activity'];
            final kind = act is Map ? act['kind'] as String? : null;
            final hasTr =
                (kind == 'listening' && act?['track'] != null) ||
                f['current_track'] != null;
            return hasTr || f['online'] == true || kind == 'online';
          })
          .toList();
      list.sort((a, b) {
        bool isListening(Map<String, dynamic> m) {
          final act = m['activity'];
          return (act is Map &&
                  act['kind'] == 'listening' &&
                  act['track'] != null) ||
              m['current_track'] != null;
        }

        return (isListening(b) ? 1 : 0) - (isListening(a) ? 1 : 0);
      });
      setState(() => _activeFriends = list.take(12).toList());
    }

    try {
      applyFriends(await Api.instance.cachedFriends());
    } catch (_) {}
    try {
      applyFriends(await Api.instance.friends());
    } catch (_) {}
  }

  void _onPresetChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _onActiveSourceChanged() {
    if (!mounted) return;
    final next = activeSearchSource.value;
    if (next == _source) return;
    setState(() => _source = next);
  }

  Future<void> _openCustomPresetSheet() async {
    final saved = await showCustomSearchPresetSheet(context);
    if (!mounted || saved == null) return;
    setState(() => _source = 'custom');
    final q = widget.nav.searchQuery.trim();
    if (q.isNotEmpty) {
      _runSearch(q);
    }
  }

  Future<(Artist, String)?> _findArtistWithFallback(String q, String src) async {
    final local = await findArtist(q, src).catchError((_) => null);
    if (local != null) return local;
    final norm = normalizeSearchSourceId(src);
    final wantsSpotify = norm == 'spotify' ||
        (norm == kCustomSearchSourceId &&
            customSearchPreset.value.sources.contains('spotify'));
    if (wantsSpotify && Api.instance.signedIn) {
      return fetchArtistServerFallback(q, source: 'spotify');
    }
    return null;
  }

  void _runSearch(String q) {
    final words = q.split(RegExp(r'\s+')).where((w) => w.isNotEmpty).length;
    final src = _source;
    final seq = ++_searchSeq;
    final fut = searchWithSelectedSource(query: q, source: src);
    fut.then((list) {
      if (mounted && seq == _searchSeq) {
        setState(() => _lastResultCount = list.length);
      }
    }).catchError((_) {});
    setState(() {
      _lastResultCount = null;
      _resultsFuture = fut;
      _artistFuture = _findArtistWithFallback(q, src);
      _lyricFuture =
          words >= 4 ? findLyricHit(q).catchError((_) => null) : null;
    });
    if (!incognitoOn.value) {
      rememberSearch(query: q)
          .then((_) {
            scheduleSync();
            return searchHistory();
          })
          .then((queries) {
            if (mounted) setState(() => _recentQueries = queries);
          })
          .catchError((_) {});
    }
  }

  void _selectSource(String src) {
    if (_source == src) return;
    tick();
    setState(() => _source = src);
    unawaited(setActiveSearchSource(src));
    final q = widget.nav.searchQuery.trim();
    if (q.isNotEmpty) {
      _runSearch(q);
    }
  }

  Future<void> _forgetQuery(String q) async {
    tick();
    try {
      await forgetSearch(query: q);
      scheduleSync();
      final next = await searchHistory().catchError((_) => <String>[]);
      if (mounted) setState(() => _recentQueries = next);
    } catch (_) {}
  }

  Future<void> _clearAllQueries() async {
    tick();
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Очистить историю поиска?'),
      message: tr('Все недавние поисковые запросы будут удалены.'),
    )) {
      return;
    }
    try {
      for (final q in _recentQueries.toList()) {
        await forgetSearch(query: q);
      }
      scheduleSync();
      if (mounted) setState(() => _recentQueries = const []);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final cs = t.colorScheme;
    final q = widget.nav.searchQuery.trim();

    return CustomScrollView(
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(22, 10, 22, 16),
          sliver: SliverToBoxAdapter(
            child: DesktopCascadeItem(
              index: 0,
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 12,
                runSpacing: 10,
                children: [
                  FlowTextVeil(
                    padX: 28,
                    padY: 14,
                    child: Text(
                      tr('Поиск'),
                      style: t.textTheme.headlineMedium?.copyWith(
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.6,
                      ),
                    ),
                  ),
                  SearchSourceWheelPicker(
                    selectedId: _source,
                    resultCount: q.isNotEmpty ? _lastResultCount : null,
                    enableCustomPreset: true,
                    customLabel: customSearchPreset.value.wheelLabel,
                    customTooltip: customSearchPreset.value.tooltipText,
                    onConfigureCustom: () => unawaited(_openCustomPresetSheet()),
                    onSelected: _selectSource,
                  ),
                ],
              ),
            ),
          ),
        ),
        if (q.isEmpty)
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(22, 0, 22, 32),
            sliver: SliverList.list(children: _buildIdleBody(context, t, cs)),
          )
        else
          ..._buildResultsSlivers(context, t, cs, q),
      ],
    );
  }

  List<Widget> _buildIdleBody(
    BuildContext context,
    ThemeData t,
    ColorScheme cs,
  ) {
    final emptyAll = _activeFriends.isEmpty &&
        _recentTracks.isEmpty &&
        _recentQueries.isEmpty;

    if (emptyAll) {
      return [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 64, horizontal: 16),
          child: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.search_rounded,
                  size: 46,
                  color: cs.outline,
                ),
                const SizedBox(height: 12),
                Text(
                  tr('Найдите трек, артиста или строчку из песни'),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 14.5,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ];
    }

    return [
      if (_activeFriends.isNotEmpty) ...[
        DesktopCascadeItem(
          index: 1,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                tr('Сейчас слушают'),
                style: t.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 6),
              DesktopCarousel(
                height: 102 + MediaQuery.textScalerOf(context).scale(24),
                child: ListView.separated(
                  padding: const EdgeInsets.fromLTRB(3, 4, 3, 4),
                  scrollDirection: Axis.horizontal,
                  dragStartBehavior: DragStartBehavior.down,
                  itemCount: _activeFriends.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 14),
                  itemBuilder: (context, i) => _FriendListeningTile(
                    friendJson: _activeFriends[i],
                    onOpenProfile: (handle) {
                      tick();
                      widget.nav.openUserProfileView(handle);
                    },
                    onPlayTrack: (rawTr) => unawaited(_playFriendTrack(rawTr)),
                  ),
                ),
              ),
              const SizedBox(height: 20),
            ],
          ),
        ),
      ],
      if (_recentTracks.isNotEmpty) ...[
        DesktopCascadeItem(
          index: 2,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                tr('Недавние'),
                style: t.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 8),
              for (var i = 0; i < _recentTracks.length; i++)
                _DesktopTrackRow(
                  displayNumber: i + 1,
                  track: _recentTracks[i],
                  isCurrent: _isTrackCurrent(_recentTracks[i]),
                  isPlaying: _isTrackPlaying(_recentTracks[i]),
                  isLiked: _isTrackLiked(_recentTracks[i]),
                  onPlay: () => _playListAt(_recentTracks, i),
                  onPlayPause: () => _togglePlayOrStart(_recentTracks, i),
                  onToggleLike: () => _toggleFav(_recentTracks[i]),
                  onArtistTap: () {
                    tick();
                    widget.nav.openArtistView(
                      _recentTracks[i].artist,
                      source: _recentTracks[i].source,
                    );
                  },
                  onMenu: () {
                    tick();
                    showTrackMenu(context, _recentTracks[i]);
                  },
                ),
              const SizedBox(height: 22),
            ],
          ),
        ),
      ],
      if (_recentQueries.isNotEmpty)
        DesktopCascadeItem(
          index: 3,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      tr('Недавние запросы'),
                      style: t.textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  TextButton(
                    style: TextButton.styleFrom(
                      shape: const StadiumBorder(),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 6,
                      ),
                    ),
                    onPressed: _clearAllQueries,
                    child: Text(tr('Очистить всё')),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              for (final query in _recentQueries)
                _RecentQueryRow(
                  query: query,
                  onTap: () {
                    tick();
                    widget.nav.setSearchQuery(query);
                  },
                  onDelete: () => unawaited(_forgetQuery(query)),
                ),
            ],
          ),
        ),
    ];
  }

  Future<void> _playFriendTrack(Map<String, dynamic> rawTr) async {
    tick();
    try {
      final t = await trackFromLink(
        source: rawTr['source'] as String? ?? '',
        id: rawTr['id'] as String? ?? '',
        title: rawTr['title'] as String? ?? '',
        artist: rawTr['artist'] as String? ?? '',
        artwork: rawTr['artwork'] as String?,
      );
      _safeAudio()?.playList([t], 0);
    } catch (_) {}
  }

  List<Widget> _buildResultsSlivers(
    BuildContext context,
    ThemeData t,
    ColorScheme cs,
    String q,
  ) {
    return [
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(22, 0, 22, 12),
        sliver: SliverToBoxAdapter(
          child: DesktopCascadeItem(
            index: 1,
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '${tr('Результаты по запросу')} «$q»',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: t.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
                TextButton.icon(
                  style: TextButton.styleFrom(shape: const StadiumBorder()),
                  onPressed: () {
                    tick();
                    widget.onClearSearch();
                  },
                  icon: const Icon(Icons.history_rounded, size: 17),
                  label: Text(tr('Недавние запросы')),
                ),
              ],
            ),
          ),
        ),
      ),
      FutureBuilder<List<Track>>(
        future: _resultsFuture,
        builder: (context, snap) {
          if (snap.connectionState != ConnectionState.done) {
            return const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.all(48),
                child: Center(child: PolyLiquidLoader()),
              ),
            );
          }
          if (snap.hasError) {
            return SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 40, horizontal: 24),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 460),
                    child: Text(
                      friendlyError(snap.error!),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 14.5,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
              ),
            );
          }
          final found = snap.data ?? const <Track>[];
          final firstArtistMatch = found.isNotEmpty &&
                  found.first.artist.trim().toLowerCase() == q.toLowerCase()
              ? (found.first.artist.trim(), found.first.source)
              : null;

          return SliverMainAxisGroup(
            slivers: [
              SliverPadding(
                padding: EdgeInsets.fromLTRB(
                  22,
                  0,
                  22,
                  found.isEmpty ? 32 : 2,
                ),
                sliver: SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_lyricFuture != null)
                        FutureBuilder<(Track, String)?>(
                          future: _lyricFuture,
                          builder: (context, hit) => hit.data == null
                              ? const SizedBox.shrink()
                              : Padding(
                                  padding: const EdgeInsets.only(bottom: 4),
                                  child: LyricHitCard(
                                    track: hit.data!.$1,
                                    line: hit.data!.$2,
                                    query: q,
                                  ),
                                ),
                        ),
                      FutureBuilder<(Artist, String)?>(
                        future: _artistFuture,
                        builder: (context, hit) {
                          final artistHit = hit.data;
                          if (artistHit != null) {
                            final tracks = artistHit.$1.tracks;
                            final curIdx = tracks.indexWhere(_isTrackCurrent);
                            final srcLabel = switch (artistHit.$2) {
                              'youtube' => 'YouTube Music',
                              'spotify' => 'Spotify',
                              'bandcamp' => 'Bandcamp',
                              _ => 'SoundCloud',
                            };
                            final followers = artistHit.$1.followers;
                            final subtitle = [
                              tr('Исполнитель'),
                              srcLabel,
                              if (followers != null && followers.isNotEmpty)
                                '${compactCount(followers)} ${tr('подписчиков')}',
                            ].join(' · ');
                            return Padding(
                              padding: const EdgeInsets.only(bottom: 4),
                              child: SearchSpotlightCard(
                                title: artistHit.$1.name,
                                subtitle: subtitle,
                                artworkUrl: artistHit.$1.avatar,
                                circularArtwork: true,
                                fallbackIcon: Icons.person_rounded,
                                isPlaying: curIdx >= 0 && _isPlaying,
                                playTooltip: tr('Слушать'),
                                onTap: () {
                                  tick();
                                  widget.nav.openArtistView(
                                    artistHit.$1.name,
                                    source: artistHit.$2,
                                  );
                                },
                                onPlayTap: tracks.isEmpty
                                    ? null
                                    : () {
                                        if (curIdx >= 0) {
                                          _togglePlayOrStart(tracks, curIdx);
                                        } else {
                                          _playListAt(tracks, 0);
                                        }
                                      },
                              ),
                            );
                          }
                          if (firstArtistMatch != null) {
                            final srcLabel = switch (firstArtistMatch.$2) {
                              'youtube' => 'YouTube Music',
                              'spotify' => 'Spotify',
                              'bandcamp' => 'Bandcamp',
                              _ => 'SoundCloud',
                            };
                            return Padding(
                              padding: const EdgeInsets.only(bottom: 4),
                              child: SearchSpotlightCard(
                                title: firstArtistMatch.$1,
                                subtitle: '${tr('Исполнитель')} · $srcLabel',
                                circularArtwork: true,
                                fallbackIcon: Icons.person_rounded,
                                onTap: () {
                                  tick();
                                  widget.nav.openArtistView(
                                    firstArtistMatch.$1,
                                    source: firstArtistMatch.$2,
                                  );
                                },
                              ),
                            );
                          }
                          return const SizedBox.shrink();
                        },
                      ),
                      if (found.isEmpty)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 40),
                          child: Center(
                            child: Text(
                              tr('Ничего не найдено'),
                              style: TextStyle(
                                fontSize: 14.5,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        )
                      else
                        _DesktopTrackTableHeader(cs: cs),
                    ],
                  ),
                ),
              ),
              if (found.isNotEmpty)
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(22, 0, 22, 32),
                  sliver: SliverList.builder(
                    itemCount: found.length,
                    itemBuilder: (context, i) => _cascadeTrackRow(
                      i,
                      _DesktopTrackRow(
                        displayNumber: i + 1,
                        track: found[i],
                        isCurrent: _isTrackCurrent(found[i]),
                        isPlaying: _isTrackPlaying(found[i]),
                        isLiked: _isTrackLiked(found[i]),
                        onPlay: () => _playListAt(found, i),
                        onPlayPause: () => _togglePlayOrStart(found, i),
                        onToggleLike: () => _toggleFav(found[i]),
                        onArtistTap: () {
                          tick();
                          widget.nav.openArtistView(
                            found[i].artist,
                            source: found[i].source,
                          );
                        },
                        onMenu: () {
                          tick();
                          showTrackMenu(context, found[i]);
                        },
                      ),
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    ];
  }
}

class _FriendListeningTile extends StatelessWidget {
  const _FriendListeningTile({
    required this.friendJson,
    required this.onOpenProfile,
    required this.onPlayTrack,
  });

  final Map<String, dynamic> friendJson;
  final void Function(String handle) onOpenProfile;
  final void Function(Map<String, dynamic> rawTrack) onPlayTrack;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final user = parseProfileUser(friendJson);
    final act = friendJson['activity'];
    final Map<String, dynamic>? rawTr = (act is Map &&
            act['kind'] == 'listening' &&
            act['track'] is Map)
        ? Map<String, dynamic>.from(act['track'] as Map)
        : (friendJson['current_track'] is Map
            ? Map<String, dynamic>.from(friendJson['current_track'] as Map)
            : null);

    final isListening = rawTr != null &&
        ((rawTr['title'] as String?)?.trim().isNotEmpty ?? false);
    final trArt = rawTr?['artwork'] as String?;
    final sub = isListening
        ? (rawTr['title'] as String? ?? '')
        : tr('В сети');

    final canAv = _canLoadArtUrl(user.avatarUrl);
    final canCov = _canLoadArtUrl(trArt);

    return SizedBox(
      width: 82,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Stack(
            clipBehavior: Clip.none,
            children: [
              Tooltip(
                message: user.name,
                child: InkWell(
                  customBorder: const CircleBorder(),
                  onTap: user.handle.isEmpty
                      ? null
                      : () => onOpenProfile(user.handle),
                  child: Container(
                    width: 58,
                    height: 58,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: cs.primaryContainer,
                    ),
                    foregroundDecoration: BoxDecoration(
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: isListening
                            ? cs.primary.withValues(alpha: 0.72)
                            : Colors.white.withValues(alpha: 0.10),
                        width: 2,
                      ),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: canAv
                        ? Padding(
                            padding: const EdgeInsets.all(1.5),
                            child: ClipOval(
                              child: SizedBox.expand(
                                child: artImage(user.avatarUrl!, size: 58),
                              ),
                            ),
                          )
                        : Center(
                            child: Text(
                              user.name.isNotEmpty
                                  ? user.name.characters.first.toUpperCase()
                                  : '?',
                              style: TextStyle(
                                fontSize: 21,
                                fontWeight: FontWeight.w800,
                                color: cs.onPrimaryContainer,
                              ),
                            ),
                          ),
                  ),
                ),
              ),
              if (isListening && canCov)
                Positioned(
                  right: -2,
                  bottom: -2,
                  child: Tooltip(
                    message:
                        '${tr('Слушать')}: ${rawTr['title'] ?? ''}',
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => onPlayTrack(rawTr),
                      child: Container(
                        width: 24,
                        height: 24,
                        padding: const EdgeInsets.all(2),
                        decoration: BoxDecoration(
                          color: DesktopTokens.s1,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(6),
                          child: SizedBox.expand(
                            child: artImage(trArt!, size: 24),
                          ),
                        ),
                      ),
                    ),
                  ),
                )
              else
                Positioned(
                  right: 1,
                  bottom: 1,
                  child: Container(
                    width: 13,
                    height: 13,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: isListening ? cs.primary : DesktopTokens.ok,
                      border: Border.all(
                        color: DesktopTokens.s1,
                        width: 2,
                      ),
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),
          GestureDetector(
            onTap: user.handle.isEmpty
                ? null
                : () => onOpenProfile(user.handle),
            child: Text(
              user.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w700,
                color: cs.onSurface,
              ),
            ),
          ),
          Text(
            sub,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 11,
              color: isListening ? cs.primary : cs.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

class _RecentQueryRow extends StatefulWidget {
  const _RecentQueryRow({
    required this.query,
    required this.onTap,
    required this.onDelete,
  });

  final String query;
  final VoidCallback onTap;
  final VoidCallback onDelete;

  @override
  State<_RecentQueryRow> createState() => _RecentQueryRowState();
}

class _RecentQueryRowState extends State<_RecentQueryRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Material(
        color: _hovered
            ? cs.onSurface.withValues(alpha: 0.06)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(14),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: widget.onTap,
          child: SizedBox(
            height: 46,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 6, 0),
              child: Row(
                children: [
                  Icon(
                    Icons.history_rounded,
                    size: 20,
                    color: cs.outline,
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Text(
                      widget.query,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                        color: cs.onSurface,
                      ),
                    ),
                  ),
                  AnimatedOpacity(
                    duration: const Duration(milliseconds: 120),
                    opacity: _hovered ? 1.0 : 0.45,
                    child: IconButton(
                      tooltip: tr('Удалить'),
                      style: IconButton.styleFrom(
                        fixedSize: const Size.square(34),
                        minimumSize: const Size.square(34),
                        padding: EdgeInsets.zero,
                      ),
                      onPressed: widget.onDelete,
                      icon: Icon(
                        Icons.close_rounded,
                        size: 18,
                        color: cs.onSurfaceVariant,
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
// DesktopArtistView (`V.artist`)
// ═══════════════════════════════════════════════════════════════════════════

class DesktopArtistView extends StatefulWidget {
  const DesktopArtistView({
    super.key,
    required this.nav,
    required this.artistName,
    this.source,
  });

  final DesktopNavController nav;
  final String artistName;
  final String? source;

  @override
  State<DesktopArtistView> createState() => _DesktopArtistViewState();
}

class _DesktopArtistViewState extends State<DesktopArtistView>
    with _TrackAudioFavoritesMixin<DesktopArtistView> {
  late String _source;
  Artist? _artist;
  List<ArtistAlbumSummary> _albums = const [];
  final ScrollController _scrollCtrl = ScrollController();
  final ValueNotifier<bool> _heroWaveVisible = ValueNotifier<bool>(true);
  final ScrollController _albumsScrollCtrl = ScrollController();
  int _albumsReqSeq = 0;
  int _artistReqSeq = 0;
  bool _loading = true;
  bool _error = false;
  bool _followed = false;
  String? _tintUrl;
  Color? _ambientRawColor;

  void _onArtistScroll() {
    if (!_scrollCtrl.hasClients) return;
    final visible = _scrollCtrl.offset < 320.0;
    if (_heroWaveVisible.value != visible) {
      _heroWaveVisible.value = visible;
    }
  }

  static String _normalizeArtistSource(String? raw) =>
      normalizeArtistSource(raw);

  static const List<SearchSourceOption> _artistSourceOptions = [
    SearchSourceOption(
      id: 'spotify',
      label: 'Spotify',
      badgeColor: Color(0xFF1DB954),
    ),
    SearchSourceOption(
      id: 'soundcloud',
      label: 'SoundCloud',
      badgeColor: Color(0xFFFF5500),
    ),
    SearchSourceOption(
      id: 'youtube',
      label: 'YouTube',
      badgeColor: Color(0xFFFF1F3D),
    ),
  ];

  @override
  void initState() {
    super.initState();
    _scrollCtrl.addListener(_onArtistScroll);
    _source = _normalizeArtistSource(widget.source);
    _initTrackAudioAndFavs();
    syncVersion.addListener(_onFollowsSyncChanged);
    profileVersion.addListener(_onFollowsSyncChanged);
    unawaited(_loadArtist(allowFallback: true));
    unawaited(_loadAlbums(widget.artistName));
  }

  @override
  void didUpdateWidget(covariant DesktopArtistView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.artistName != widget.artistName ||
        oldWidget.source != widget.source) {
      _source = _normalizeArtistSource(widget.source);
      _tintUrl = null;
      _ambientRawColor = null;
      if (oldWidget.artistName != widget.artistName) {
        _artist = null;
        _followed = false;
        _error = false;
        _loading = true;
        _albums = const [];
        if (_scrollCtrl.hasClients && _scrollCtrl.offset != 0.0) {
          _scrollCtrl.jumpTo(0.0);
        }
        _heroWaveVisible.value = true;
        unawaited(_loadAlbums(widget.artistName));
      } else {
        _heroWaveVisible.value =
            !_scrollCtrl.hasClients || _scrollCtrl.offset < 320.0;
      }
      unawaited(_loadArtist(allowFallback: true));
    }
  }

  @override
  void dispose() {
    _scrollCtrl.removeListener(_onArtistScroll);
    _scrollCtrl.dispose();
    _heroWaveVisible.dispose();
    _albumsScrollCtrl.dispose();
    syncVersion.removeListener(_onFollowsSyncChanged);
    profileVersion.removeListener(_onFollowsSyncChanged);
    _disposeTrackAudioAndFavs();
    super.dispose();
  }

  Future<void> _loadAlbums(String artistName) async {
    final clean = artistName.trim();
    if (clean.isEmpty) return;
    final seq = ++_albumsReqSeq;
    try {
      final list = await fetchArtistAlbums(clean);
      if (!mounted || seq != _albumsReqSeq) return;
      setState(() => _albums = list);
    } catch (_) {}
  }

  void _scrollAlbumsBy(double delta) {
    if (!_albumsScrollCtrl.hasClients) return;
    final pos = _albumsScrollCtrl.position;
    final target = (pos.pixels + delta).clamp(0.0, pos.maxScrollExtent);
    unawaited(
      _albumsScrollCtrl.animateTo(
        target,
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
      ),
    );
  }

  void _resolveArtistTint(String? url) {
    if (_tintUrl == url) return;
    _tintUrl = url;
    if (!_canLoadArtUrl(url)) {
      if (_ambientRawColor != null && mounted) {
        setState(() => _ambientRawColor = null);
      } else {
        _ambientRawColor = null;
      }
      return;
    }
    final cached = peekAmbientCoverGlow(url);
    if (cached != null) {
      if (_ambientRawColor != cached && mounted) {
        setState(() => _ambientRawColor = cached);
      } else {
        _ambientRawColor = cached;
      }
      return;
    }
    _ambientRawColor = null;
    resolveAmbientCoverGlow(url!).then((c) {
      if (!mounted || _tintUrl != url || c == null) return;
      if (_ambientRawColor != c) {
        setState(() => _ambientRawColor = c);
      }
    }).catchError((_) {});
  }

  void _onFollowsSyncChanged() {
    if (!mounted || !Api.instance.signedIn) return;
    unawaited(_refreshFollowState());
  }

  Future<void> _refreshFollowState() async {
    try {
      final list = await followed();
      final primary = (_artist?.name ?? widget.artistName).trim().toLowerCase();
      final fallback = widget.artistName.trim().toLowerCase();
      final flw = list.any((a) {
        final norm = a.name.trim().toLowerCase();
        return norm == primary || norm == fallback;
      });
      if (mounted && flw != _followed) {
        setState(() => _followed = flw);
      }
    } catch (_) {}
  }

  Future<void> _loadArtist({required bool allowFallback}) async {
    final seq = ++_artistReqSeq;
    final name = widget.artistName;
    final requestedSrc = _source;
    setState(() {
      _loading = true;
      _error = false;
    });

    Artist? info;
    String usedSrc = requestedSrc;
    try {
      info = await loadArtistWithServerFallback(
        source: requestedSrc,
        name: name,
      );
    } catch (_) {}
    if (!mounted || seq != _artistReqSeq || widget.artistName != name) return;

    if ((info == null || info.tracks.isEmpty) && allowFallback) {
      for (final altSrc in const ['spotify', 'soundcloud', 'youtube']) {
        if (altSrc == requestedSrc) continue;
        if (!mounted || seq != _artistReqSeq || widget.artistName != name) {
          return;
        }
        try {
          final alt = await loadArtistWithServerFallback(
            source: altSrc,
            name: name,
          );
          if (!mounted || seq != _artistReqSeq || widget.artistName != name) {
            return;
          }
          if (alt.tracks.isNotEmpty) {
            info = alt;
            usedSrc = altSrc;
            break;
          }
          info ??= alt;
        } catch (_) {}
      }
    }

    bool flw = false;
    if (Api.instance.signedIn) {
      try {
        final list = await followed();
        if (!mounted || seq != _artistReqSeq || widget.artistName != name) {
          return;
        }
        final primary = (info?.name ?? name).trim().toLowerCase();
        final fallback = name.trim().toLowerCase();
        flw = list.any((a) {
          final norm = a.name.trim().toLowerCase();
          return norm == primary || norm == fallback;
        });
      } catch (_) {}
    }

    if (!mounted || seq != _artistReqSeq || widget.artistName != name) return;
    setState(() {
      _source = usedSrc;
      _artist = info;
      _followed = flw;
      _loading = false;
      _error = info == null;
    });
    _resolveArtistTint(info?.avatar);
    final canonical = info?.name.trim() ?? '';
    if (_albums.isEmpty &&
        canonical.isNotEmpty &&
        canonical.toLowerCase() != name.trim().toLowerCase()) {
      unawaited(_loadAlbums(canonical));
    }
  }

  Future<void> _toggleFollow() async {
    if (!Api.instance.signedIn || (_loading && _artist == null)) return;
    tick();
    final targetSeq = _artistReqSeq;
    final targetArtist = _artist?.name ?? widget.artistName;
    final targetAvatar = _artist?.avatar;
    final targetSource = _source;
    final want = !_followed;
    setState(() => _followed = want);
    try {
      await toggleArtistFollowWithServer(
        source: targetSource,
        name: targetArtist,
        avatar: targetAvatar,
        follow: want,
      );
    } catch (_) {
      if (mounted && targetSeq == _artistReqSeq) {
        setState(() => _followed = !want);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final cs = t.colorScheme;
    final info = _artist;
    final displayName =
        (info?.name.trim().isNotEmpty == true) ? info!.name : widget.artistName;
    final avUrl = info?.avatar;
    final canAv = _canLoadArtUrl(avUrl);
    final tracks = info?.tracks ?? const <Track>[];
    final followersStr = (info?.followers != null && info!.followers!.isNotEmpty)
        ? '${compactCount(info.followers!)} ${tr('подписчиков')}'
        : '';

    return CustomScrollView(
      controller: _scrollCtrl,
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.fromLTRB(22, 8, 22, 0),
          sliver: SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    _DesktopBackPill(onTap: () {
                      tick();
                      widget.nav.goBack();
                    }),
                    const Spacer(),
                    SearchSourceWheelPicker(
                      selectedId: _source,
                      compact: true,
                      options: _artistSourceOptions,
                      onSelected: (next) {
                        if (_source == next) return;
                        tick();
                        setState(() => _source = next);
                        unawaited(_loadArtist(allowFallback: false));
                      },
                    ),
                  ],
                ),
                const SizedBox(height: 18),
                Builder(
                  builder: (context) {
                    final isDark = t.brightness == Brightness.dark;
                    final ink = isDark ? Colors.white : const Color(0xFF101012);
                    return Padding(
                      padding: const EdgeInsets.fromLTRB(4, 12, 4, 18),
                      child: LayoutBuilder(
                        builder: (context, c) {
                          final compact = c.maxWidth < 580;
                          final avatarDim = compact ? 96.0 : 120.0;
                          final avatar = Container(
                            width: avatarDim,
                            height: avatarDim,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: isDark
                                  ? const Color(0xFF151518)
                                  : const Color(0xFFE7E6E0),
                              border: Border.all(
                                color: ink.withValues(alpha: isDark ? 0.14 : 0.11),
                                width: 1.0,
                              ),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: canAv
                                ? ClipOval(
                                    child: SizedBox.expand(
                                      child: artImage(avUrl!, size: avatarDim),
                                    ),
                                  )
                                : Center(
                                    child: Text(
                                      displayName.isNotEmpty
                                          ? displayName.characters.first
                                              .toUpperCase()
                                          : '?',
                                      style: TextStyle(
                                        fontSize: compact ? 34 : 44,
                                        fontWeight: FontWeight.w800,
                                        color: ink.withValues(alpha: 0.88),
                                      ),
                                    ),
                                  ),
                          );

                          final heroInfo = Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                tr('Исполнитель').toUpperCase(),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: 1.35,
                                  color: ink.withValues(alpha: 0.46),
                                ),
                              ),
                              const SizedBox(height: 5),
                              Text(
                                displayName,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: t.textTheme.headlineLarge?.copyWith(
                                  fontSize: compact ? 28 : 34,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: -0.8,
                                  color: ink,
                                ),
                              ),
                              if (followersStr.isNotEmpty) ...[
                                const SizedBox(height: 4),
                                Text(
                                  followersStr,
                                  style: TextStyle(
                                    fontSize: 13.2,
                                    color: ink.withValues(alpha: 0.54),
                                  ),
                                ),
                              ],
                              const SizedBox(height: 15),
                              Wrap(
                                spacing: 9,
                                runSpacing: 8,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  _HeroPlayCircleButton(
                                    enabled: tracks.isNotEmpty,
                                    onPressed: () {
                                      tick();
                                      _safeAudio()?.playList(
                                        tracks,
                                        0,
                                        shuffle: false,
                                      );
                                    },
                                  ),
                                  _HeroTonalIconButton(
                                    tooltip: tr('Перемешать'),
                                    icon: Icons.shuffle_rounded,
                                    enabled: tracks.isNotEmpty,
                                    onPressed: () {
                                      tick();
                                      _safeAudio()?.playList(
                                        tracks,
                                        0,
                                        shuffle: true,
                                      );
                                    },
                                  ),
                                  if (Api.instance.signedIn)
                                    Material(
                                      color: _followed
                                          ? ink.withValues(
                                              alpha: isDark ? 0.14 : 0.10,
                                            )
                                          : ink.withValues(
                                              alpha: isDark ? 0.055 : 0.045,
                                            ),
                                      shape: StadiumBorder(
                                        side: BorderSide(
                                          color: ink.withValues(
                                            alpha: _followed ? 0.24 : 0.11,
                                          ),
                                          width: 1,
                                        ),
                                      ),
                                      clipBehavior: Clip.antiAlias,
                                      child: InkWell(
                                        onTap: (_loading && _artist == null)
                                            ? null
                                            : _toggleFollow,
                                        child: SizedBox(
                                          height: 38,
                                          child: Padding(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 15,
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Icon(
                                                  _followed
                                                      ? Icons.check_rounded
                                                      : Icons.add_rounded,
                                                  size: 16.5,
                                                  color: ink.withValues(
                                                    alpha: 0.90,
                                                  ),
                                                ),
                                                const SizedBox(width: 7),
                                                Text(
                                                  _followed
                                                      ? tr('Вы подписаны')
                                                      : tr('Подписаться'),
                                                  style: TextStyle(
                                                    fontSize: 13,
                                                    fontWeight: FontWeight.w500,
                                                    color: ink.withValues(
                                                      alpha: 0.90,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ],
                          );

                          if (compact) {
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                avatar,
                                const SizedBox(height: 16),
                                heroInfo,
                              ],
                            );
                          }
                          return Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              avatar,
                              const SizedBox(width: 24),
                              Expanded(child: heroInfo),
                            ],
                          );
                        },
                      ),
                    );
                  },
                ),
        const SizedBox(height: 22),
        if (_albums.isNotEmpty) ...[
          Row(
            children: [
              Text(
                tr('Альбомы'),
                style: t.textTheme.titleLarge?.copyWith(
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: cs.onSurface.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '${_albums.length}',
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
              const Spacer(),
              IconButton(
                tooltip: tr('Назад'),
                visualDensity: VisualDensity.compact,
                onPressed: () => _scrollAlbumsBy(-340),
                icon: Icon(
                  Icons.chevron_left_rounded,
                  size: 20,
                  color: cs.onSurfaceVariant,
                ),
              ),
              IconButton(
                tooltip: tr('Вперёд'),
                visualDensity: VisualDensity.compact,
                onPressed: () => _scrollAlbumsBy(340),
                icon: Icon(
                  Icons.chevron_right_rounded,
                  size: 20,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          DesktopCarousel(
            height: 214,
            child: ListView.separated(
              controller: _albumsScrollCtrl,
              scrollDirection: Axis.horizontal,
              dragStartBehavior: DragStartBehavior.down,
              itemCount: _albums.length,
              separatorBuilder: (_, _) => const SizedBox(width: 14),
              itemBuilder: (context, idx) {
                final alb = _albums[idx];
                return _DesktopArtistAlbumCard(
                  album: alb,
                  onTap: () {
                    tick();
                    widget.nav.openCatalogAlbumView(alb);
                  },
                );
              },
            ),
          ),
          const SizedBox(height: 24),
        ],
        if (_loading)
          const Padding(
            padding: EdgeInsets.all(48),
            child: Center(child: PolyLiquidLoader()),
          )
        else if (_error && tracks.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 42),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.music_off_rounded, size: 42, color: cs.outline),
                  const SizedBox(height: 12),
                  Text(
                    tr('Артист не найден'),
                    style: TextStyle(color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          )
        else if (tracks.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 40),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.music_off_rounded, size: 42, color: cs.outline),
                  const SizedBox(height: 12),
                  Text(
                    tr('Треков этого артиста не нашлось'),
                    style: TextStyle(color: cs.onSurfaceVariant),
                  ),
                  const SizedBox(height: 14),
                  Builder(
                    builder: (ctx) {
                      final isDark = Theme.of(ctx).brightness == Brightness.dark;
                      final ink = isDark ? Colors.white : const Color(0xFF101012);
                      return Material(
                        color: ink.withValues(alpha: isDark ? 0.055 : 0.045),
                        shape: StadiumBorder(
                          side: BorderSide(
                            color: ink.withValues(alpha: 0.12),
                            width: 1,
                          ),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          onTap: () {
                            tick();
                            widget.nav.setSearchQuery(widget.artistName);
                            widget.nav.selectTab(DesktopNavTab.search);
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 9,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.search_rounded,
                                  size: 16.5,
                                  color: ink.withValues(alpha: 0.86),
                                ),
                                const SizedBox(width: 7),
                                Text(
                                  '${tr('Искать')} «${widget.artistName}»',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w500,
                                    color: ink.withValues(alpha: 0.90),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ],
              ),
            ),
          )
        else ...[
          Text(
            tr('Популярные треки'),
            style: t.textTheme.titleLarge?.copyWith(
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 10),
          _DesktopTrackTableHeader(cs: cs),
        ],
              ],
            ),
          ),
        ),
        if (!_loading && tracks.isNotEmpty)
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(22, 2, 22, 32),
            sliver: SliverList.builder(
              itemCount: tracks.length,
              itemBuilder: (context, i) => _cascadeTrackRow(
                i,
                _DesktopTrackRow(
                  displayNumber: i + 1,
                  track: tracks[i],
                  isCurrent: _isTrackCurrent(tracks[i]),
                  isPlaying: _isTrackPlaying(tracks[i]),
                  isLiked: _isTrackLiked(tracks[i]),
                  onPlay: () => _playListAt(tracks, i),
                  onPlayPause: () => _togglePlayOrStart(tracks, i),
                  onToggleLike: () => _toggleFav(tracks[i]),
                  onArtistTap: tracks[i].artist.trim().toLowerCase() ==
                          displayName.trim().toLowerCase()
                      ? null
                      : () {
                          tick();
                          widget.nav.openArtistView(
                            tracks[i].artist,
                            source: tracks[i].source,
                          );
                        },
                  onMenu: () {
                    tick();
                    showTrackMenu(context, tracks[i]);
                  },
                ),
              ),
            ),
          )
        else
          const SliverToBoxAdapter(child: SizedBox(height: 32)),
      ],
    );
  }
}

class _DesktopArtistAlbumCard extends StatefulWidget {
  const _DesktopArtistAlbumCard({
    required this.album,
    required this.onTap,
  });

  final ArtistAlbumSummary album;
  final VoidCallback onTap;

  @override
  State<_DesktopArtistAlbumCard> createState() =>
      _DesktopArtistAlbumCardState();
}

class _DesktopArtistAlbumCardState extends State<_DesktopArtistAlbumCard> {
  bool _hovered = false;

  String _kindLabel(String k) => switch (k.toLowerCase()) {
        'ep' => tr('EP'),
        'single' => tr('Сингл'),
        _ => tr('Альбом'),
      };

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? Colors.white : const Color(0xFF101012);
    final alb = widget.album;
    final canArt = _canLoadArtUrl(alb.artwork);
    final subParts = <String>[
      if (alb.year != null && alb.year! > 0) '${alb.year}',
      _kindLabel(alb.kind),
    ];
    final subtitle = subParts.join(' · ');

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: SizedBox(
          width: 146,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: AspectRatio(
                  aspectRatio: 1,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      AnimatedContainer(
                        duration: const Duration(milliseconds: 160),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(10),
                          border: Border.all(
                            color: ink.withValues(
                              alpha: _hovered ? 0.28 : 0.10,
                            ),
                            width: 1,
                          ),
                        ),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(9),
                          child: canArt
                              ? artImage(alb.artwork!, size: 152)
                              : DecoratedBox(
                                  decoration: BoxDecoration(
                                    color: isDark
                                        ? const Color(0xFF141417)
                                        : const Color(0xFFE6E5DF),
                                  ),
                                  child: Center(
                                    child: Icon(
                                      Icons.album_rounded,
                                      size: 40,
                                      color: ink.withValues(alpha: 0.34),
                                    ),
                                  ),
                                ),
                        ),
                      ),
                      Positioned(
                        right: 8,
                        bottom: 8,
                        child: AnimatedOpacity(
                          duration: const Duration(milliseconds: 140),
                          opacity: _hovered ? 1.0 : 0.0,
                          child: Container(
                            width: 34,
                            height: 34,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: isDark
                                  ? Colors.white
                                  : const Color(0xFF101012),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.36),
                                  blurRadius: 10,
                                  offset: const Offset(0, 4),
                                ),
                              ],
                            ),
                            child: Icon(
                              Icons.play_arrow_rounded,
                              size: 20,
                              color: isDark ? Colors.black : Colors.white,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Text(
                alb.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  color: cs.onSurface,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// DesktopSharedPlaylistView (`V.shared`)
// ═══════════════════════════════════════════════════════════════════════════

class DesktopSharedPlaylistView extends StatefulWidget {
  const DesktopSharedPlaylistView({
    super.key,
    required this.nav,
    required this.code,
  });

  final DesktopNavController nav;
  final String code;

  @override
  State<DesktopSharedPlaylistView> createState() =>
      _DesktopSharedPlaylistViewState();
}

class _DesktopSharedPlaylistViewState extends State<DesktopSharedPlaylistView>
    with _TrackAudioFavoritesMixin<DesktopSharedPlaylistView> {
  bool _loading = true;
  bool _notFound = false;
  String _name = '';
  String _owner = '';
  List<Track> _tracks = const [];
  bool _saving = false;
  String? _savedPlaylistId;
  bool _liked = false;
  int _likes = 0;

  @override
  void initState() {
    super.initState();
    WsClient.instance.subscribeTopic('playlist:${widget.code}');
    WsClient.instance.lastPlaylistLikeEvent.addListener(_onWsPlaylistLike);
    _initTrackAudioAndFavs();
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant DesktopSharedPlaylistView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.code != widget.code) {
      WsClient.instance.unsubscribeTopic('playlist:${oldWidget.code}');
      WsClient.instance.subscribeTopic('playlist:${widget.code}');
      _savedPlaylistId = null;
      _liked = false;
      _likes = 0;
      unawaited(_load());
    }
  }

  @override
  void dispose() {
    WsClient.instance.lastPlaylistLikeEvent.removeListener(_onWsPlaylistLike);
    WsClient.instance.unsubscribeTopic('playlist:${widget.code}');
    _disposeTrackAudioAndFavs();
    super.dispose();
  }

  void _onWsPlaylistLike() {
    final ev = WsClient.instance.lastPlaylistLikeEvent.value;
    if (!mounted || ev == null || ev['code'] != widget.code) return;
    final likesN = (ev['likes'] as num?)?.toInt();
    final likedBy = (ev['liked_by'] as num?)?.toInt();
    final meId = Api.instance.account.value?.id;
    setState(() {
      if (likesN != null) _likes = likesN;
      if (meId != null && likedBy == meId && ev['liked'] is bool) {
        _liked = ev['liked'] == true;
      }
    });
  }

  Future<void> _load() async {
    final code = widget.code;
    setState(() {
      _loading = true;
      _notFound = false;
    });
    try {
      final r = await Api.instance.sharedPlaylist(code);
      final rawList = (r['tracks'] as List? ?? const []).whereType<Map>();
      final built = await Future.wait([
        for (final raw in rawList)
          trackFromLink(
            source: raw['source'] as String? ?? '',
            id: raw['id'] as String? ?? '',
            title: raw['title'] as String? ?? '',
            artist: raw['artist'] as String? ?? '',
            artwork: raw['artwork'] as String?,
          ).then<Track?>((t) {
            final dur = (raw['duration_sec'] as num?)?.toDouble() ??
                (raw['duration'] as num?)?.toDouble() ??
                0.0;
            if (dur > 0 && t.durationSec <= 0) {
              return Track(
                source: t.source,
                id: t.id,
                title: t.title,
                artist: t.artist,
                artwork: t.artwork,
                durationSec: dur,
                url: t.url,
              );
            }
            return t;
          }, onError: (_) => null),
      ]);
      final tracks = <Track>[for (final t in built) ?t];
      final name = (r['name'] as String? ?? '').trim();
      final owner = (r['owner'] as String? ?? '').trim();

      String? existingId;
      if (tracks.isNotEmpty) {
        try {
          final sig = [for (final t in tracks) '${t.source}:${t.id}'].join('|');
          for (final p in await playlists()) {
            if (p.name.trim() == name && p.tracks.length == tracks.length) {
              final pSig =
                  [for (final t in p.tracks) '${t.source}:${t.id}'].join('|');
              if (pSig == sig) {
                existingId = p.id;
                break;
              }
            }
          }
        } catch (_) {}
      }

      if (!mounted || widget.code != code) return;
      setState(() {
        _name = name.isNotEmpty ? name : tr('Плейлист');
        _owner = owner;
        _tracks = tracks;
        _savedPlaylistId = existingId;
        _loading = false;
        _notFound = false;
      });

      if (Api.instance.signedIn && !_isWidgetTest()) {
        Api.instance.playlistLikes(code).then((lr) {
          if (!mounted || widget.code != code) return;
          setState(() {
            _liked = lr['liked'] == true;
            _likes = math.max(0, (lr['likes'] as num?)?.toInt() ?? 0);
          });
        }).catchError((_) {});
      }
    } catch (_) {
      if (!mounted || widget.code != code) return;
      setState(() {
        _loading = false;
        _notFound = true;
      });
    }
  }

  Future<void> _savePlaylist() async {
    if (_savedPlaylistId != null) {
      tick();
      widget.nav.openPlaylist(_savedPlaylistId!);
      return;
    }
    if (_saving || _tracks.isEmpty) return;
    tick();
    setState(() => _saving = true);
    final m = ScaffoldMessenger.of(context);
    try {
      final p = await createPlaylist(name: _name);
      await addTracksToPlaylist(id: p.id, tracks: _tracks);
      playlistsVersion.value++;
      unawaited(
        OfflineManager.instance.onTracksAddedToPlaylist(
          _tracks,
          playlistId: p.id,
          playlistName: p.name,
        ),
      );
      scheduleSync();
      if (mounted) setState(() => _savedPlaylistId = p.id);
      m.showSnackBar(
        SnackBar(
          content: Text(
            tr('Плейлист «{name}» сохранён в медиатеку')
                .replaceAll('{name}', _name),
          ),
          action: SnackBarAction(
            label: tr('Открыть'),
            onPressed: () => widget.nav.openPlaylist(p.id),
          ),
        ),
      );
    } catch (_) {
      m.showSnackBar(
        SnackBar(content: Text(tr('Не получилось сохранить'))),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _togglePlaylistLike() async {
    if (!Api.instance.signedIn) return;
    tick();
    final was = _liked;
    setState(() {
      _liked = !was;
      _likes = math.max(0, _likes + (was ? -1 : 1));
    });
    try {
      final r = await Api.instance.togglePlaylistLike(widget.code);
      if (mounted) {
        setState(() {
          _liked = r['liked'] == true;
          _likes = math.max(0, (r['likes'] as num?)?.toInt() ?? _likes);
        });
      }
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _liked = was;
        _likes = math.max(0, _likes + (was ? 1 : -1));
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('Не получилось — проверь интернет'))),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final cs = t.colorScheme;

    if (_loading) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(22, 8, 22, 32),
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: _DesktopBackPill(onTap: () {
              tick();
              widget.nav.goBack();
            }),
          ),
          const Padding(
            padding: EdgeInsets.all(64),
            child: Center(child: PolyLiquidLoader()),
          ),
        ],
      );
    }

    if (_notFound) {
      return ListView(
        padding: const EdgeInsets.fromLTRB(22, 8, 22, 32),
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: _DesktopBackPill(onTap: () {
              tick();
              widget.nav.goBack();
            }),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 64),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.link_off_rounded, size: 46, color: cs.outline),
                  const SizedBox(height: 12),
                  Text(
                    tr('Плейлист не найден — возможно, его удалили.'),
                    textAlign: TextAlign.center,
                    style: TextStyle(color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          ),
        ],
      );
    }

    final durStr = _formatTotalDuration(_tracks);
    final metaLine = [
      tracksWordShare(_tracks.length),
      if (durStr.isNotEmpty) durStr,
    ].join(' · ');
    final firstArt = _tracks.isNotEmpty ? _tracks.first.artwork : null;
    final canArt = _canLoadArtUrl(firstArt);
    final kick = _owner.isNotEmpty
        ? '${tr('Плейлист')} · ${tr('от {name}').replaceAll('{name}', _owner)}'
        : tr('Плейлист');

    return ListView(
      padding: const EdgeInsets.fromLTRB(22, 8, 22, 32),
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: _DesktopBackPill(onTap: () {
            tick();
            widget.nav.goBack();
          }),
        ),
        const SizedBox(height: 16),
        LayoutBuilder(
          builder: (context, c) {
            final compact = c.maxWidth < 600;
            final coverDim = compact ? 128.0 : 156.0;
            final coverRadius = BorderRadius.circular(12);
            final coverWidget = Container(
              width: coverDim,
              height: coverDim,
              decoration: BoxDecoration(
                borderRadius: coverRadius,
                color: canArt ? DesktopTokens.elevatedSurface(context) : null,
                gradient: canArt
                    ? null
                    : LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [cs.primary, cs.tertiaryContainer],
                      ),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withValues(alpha: 0.36),
                    blurRadius: 26,
                    offset: const Offset(0, 12),
                  ),
                ],
              ),
              clipBehavior: Clip.antiAlias,
              child: canArt
                  ? ClipRRect(
                      borderRadius: coverRadius,
                      child: SizedBox.expand(
                        child: artImage(firstArt!, size: coverDim),
                      ),
                    )
                  : Center(
                      child: Icon(
                        Icons.queue_music_rounded,
                        size: coverDim * 0.42,
                        color: cs.onPrimary,
                      ),
                    ),
            );

            final body = Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                FlowTextVeil(
                  padX: 26,
                  padY: 14,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        kick.toUpperCase(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1.0,
                          color: cs.primary,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: t.textTheme.headlineLarge?.copyWith(
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.8,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        metaLine,
                        style: TextStyle(
                          fontSize: 14,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    _HeroPlayCircleButton(
                      enabled: _tracks.isNotEmpty,
                      onPressed: () {
                        tick();
                        _safeAudio()?.playList(_tracks, 0, shuffle: false);
                      },
                    ),
                    _HeroTonalIconButton(
                      tooltip: tr('Перемешать'),
                      icon: Icons.shuffle_rounded,
                      enabled: _tracks.isNotEmpty,
                      onPressed: () {
                        tick();
                        _safeAudio()?.playList(_tracks, 0, shuffle: true);
                      },
                    ),
                    FilledButton.tonalIcon(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 40),
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        shape: const StadiumBorder(),
                        backgroundColor: _savedPlaylistId != null
                            ? cs.primaryContainer
                            : null,
                        foregroundColor: _savedPlaylistId != null
                            ? cs.onPrimaryContainer
                            : null,
                      ),
                      onPressed: _tracks.isEmpty || _saving ? null : _savePlaylist,
                      icon: _saving
                          ? const SizedBox.square(
                              dimension: 16,
                              child: PolyLiquidLoader(strokeWidth: 2),
                            )
                          : Icon(
                              _savedPlaylistId != null
                                  ? Icons.check_rounded
                                  : Icons.library_add_rounded,
                              size: 18,
                            ),
                      label: Text(
                        _saving
                            ? tr('Сохраняю…')
                            : (_savedPlaylistId != null
                                ? '${tr('Сохранено')} · ${tr('Открыть')}'
                                : tr('Сохранить себе')),
                      ),
                    ),
                    Tooltip(
                      message: tr('Нравится'),
                      child: Material(
                        color: _liked
                            ? cs.secondaryContainer
                            : cs.onSurface.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(999),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          onTap: _togglePlaylistLike,
                          child: SizedBox(
                            height: 44,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    _liked
                                        ? Icons.favorite_rounded
                                        : Icons.favorite_border_rounded,
                                    size: 20,
                                    color: _liked
                                        ? cs.primary
                                        : cs.onSurfaceVariant,
                                  ),
                                  if (_likes > 0) ...[
                                    const SizedBox(width: 6),
                                    Text(
                                      '$_likes',
                                      style: TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w700,
                                        color: _liked
                                            ? cs.onSecondaryContainer
                                            : cs.onSurface,
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            );

            if (compact) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  coverWidget,
                  const SizedBox(height: 16),
                  body,
                ],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                coverWidget,
                const SizedBox(width: 24),
                Expanded(child: body),
              ],
            );
          },
        ),
        const SizedBox(height: 22),
        if (_tracks.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 42),
            child: Center(
              child: Text(
                tr('В плейлисте нет треков'),
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
            ),
          )
        else ...[
          _DesktopTrackTableHeader(cs: cs),
          const SizedBox(height: 2),
          for (var i = 0; i < _tracks.length; i++)
            _cascadeTrackRow(
              i,
              _DesktopTrackRow(
                displayNumber: i + 1,
                track: _tracks[i],
                isCurrent: _isTrackCurrent(_tracks[i]),
                isPlaying: _isTrackPlaying(_tracks[i]),
                isLiked: _isTrackLiked(_tracks[i]),
                onPlay: () => _playListAt(_tracks, i),
                onPlayPause: () => _togglePlayOrStart(_tracks, i),
                onToggleLike: () => _toggleFav(_tracks[i]),
                onArtistTap: () {
                  tick();
                  widget.nav.openArtistView(
                    _tracks[i].artist,
                    source: _tracks[i].source,
                  );
                },
                onMenu: () {
                  tick();
                  showTrackMenu(context, _tracks[i]);
                },
              ),
            ),
        ],
      ],
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// DesktopAlbumView (`DesktopNavTab.album`)
// ═══════════════════════════════════════════════════════════════════════════

class DesktopAlbumView extends StatefulWidget {
  const DesktopAlbumView({
    super.key,
    required this.nav,
    required this.seedTrack,
    this.catalogAlbum,
  });

  final DesktopNavController nav;
  final Track seedTrack;
  final ArtistAlbumSummary? catalogAlbum;

  @override
  State<DesktopAlbumView> createState() => _DesktopAlbumViewState();
}

class _DesktopAlbumViewState extends State<DesktopAlbumView>
    with _TrackAudioFavoritesMixin<DesktopAlbumView> {
  AlbumData? _album;
  bool _loading = true;
  bool _saving = false;
  String? _savedPlaylistId;
  int _loadSeq = 0;

  @override
  void initState() {
    super.initState();
    _initTrackAudioAndFavs();
    _startLoad();
  }

  @override
  void didUpdateWidget(covariant DesktopAlbumView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.catalogAlbum?.id != oldWidget.catalogAlbum?.id ||
        widget.seedTrack.source != oldWidget.seedTrack.source ||
        widget.seedTrack.id != oldWidget.seedTrack.id ||
        widget.seedTrack.title != oldWidget.seedTrack.title) {
      _savedPlaylistId = null;
      _startLoad();
    }
  }

  @override
  void dispose() {
    _disposeTrackAudioAndFavs();
    super.dispose();
  }

  void _startLoad({bool forceRefresh = false}) {
    if (!forceRefresh) {
      final cached = widget.catalogAlbum != null
          ? peekCachedCatalogAlbum(widget.catalogAlbum!)
          : peekCachedTrackAlbum(widget.seedTrack);
      if (cached != null) {
        ++_loadSeq;
        if (mounted) {
          setState(() {
            _album = cached;
            _loading = false;
          });
        } else {
          _album = cached;
          _loading = false;
        }
        unawaited(_detectSavedPlaylist(cached));
        return;
      }
    }
    unawaited(_load(forceRefresh: forceRefresh));
  }

  Future<void> _load({bool forceRefresh = false}) async {
    final seq = ++_loadSeq;
    if (mounted) {
      setState(() {
        _loading = true;
        if (forceRefresh) {
          _album = null;
          _savedPlaylistId = null;
        }
      });
    } else {
      _loading = true;
    }

    final res = widget.catalogAlbum != null
        ? await fetchCatalogAlbum(
            widget.catalogAlbum!,
            forceRefresh: forceRefresh,
          )
        : await fetchTrackAlbum(
            widget.seedTrack,
            forceRefresh: forceRefresh,
          );
    if (!mounted || seq != _loadSeq) return;
    setState(() {
      _album = res;
      _loading = false;
    });
    if (res != null) {
      unawaited(_detectSavedPlaylist(res));
    }
  }

  Future<void> _detectSavedPlaylist(AlbumData album) async {
    if (album.tracks.isEmpty) return;
    try {
      final sig = [for (final t in album.tracks) '${t.source}:${t.id}'].join('|');
      String? existingId;
      for (final p in await playlists()) {
        if (p.name.trim() == album.title.trim() &&
            p.tracks.length == album.tracks.length) {
          final pSig =
              [for (final t in p.tracks) '${t.source}:${t.id}'].join('|');
          if (pSig == sig) {
            existingId = p.id;
            break;
          }
        }
      }
      if (mounted && _album == album && existingId != _savedPlaylistId) {
        setState(() => _savedPlaylistId = existingId);
      }
    } catch (_) {}
  }

  Future<void> _saveAsPlaylist(AlbumData album) async {
    if (_savedPlaylistId != null) {
      tick();
      widget.nav.openPlaylist(_savedPlaylistId!);
      return;
    }
    if (_saving || album.tracks.isEmpty) return;
    tick();
    setState(() => _saving = true);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final p = await createPlaylist(name: album.title);
      await addTracksToPlaylist(id: p.id, tracks: album.tracks);
      playlistsVersion.value++;
      unawaited(
        OfflineManager.instance.onTracksAddedToPlaylist(
          album.tracks,
          playlistId: p.id,
          playlistName: p.name,
        ),
      );
      scheduleSync();
      if (mounted) setState(() => _savedPlaylistId = p.id);
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            tr('Плейлист «{name}» сохранён в медиатеку')
                .replaceAll('{name}', album.title),
          ),
          action: SnackBarAction(
            label: tr('Открыть'),
            onPressed: () => widget.nav.openPlaylist(p.id),
          ),
        ),
      );
    } catch (_) {
      messenger.showSnackBar(
        SnackBar(content: Text(tr('Не получилось сохранить'))),
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _openSeedArtist(String artistName, {String? source}) {
    final trimmed = artistName.trim();
    if (trimmed.isEmpty) return;
    tick();
    widget.nav.openArtistView(
      trimmed,
      source: (source != null && source.isNotEmpty)
          ? source
          : widget.seedTrack.source,
    );
  }

  void _searchSeedInApp() {
    tick();
    final q = [
      widget.seedTrack.artist.trim(),
      widget.seedTrack.title.trim(),
    ].where((s) => s.isNotEmpty).join(' ');
    if (q.isNotEmpty) {
      widget.nav.setSearchQuery(q);
    }
    widget.nav.selectTab(DesktopNavTab.search);
  }

  Widget _buildAlbumCover(
    ColorScheme cs, {
    required String? artUrl,
    required double coverDim,
    required BorderRadius coverRadius,
  }) {
    final canArt = _canLoadArtUrl(artUrl);
    return Container(
      width: coverDim,
      height: coverDim,
      decoration: BoxDecoration(
        borderRadius: coverRadius,
        color: canArt ? cs.surfaceContainerHigh : null,
        gradient: canArt
            ? null
            : LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [cs.primary, cs.tertiaryContainer],
              ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.36),
            blurRadius: 26,
            offset: const Offset(0, 12),
          ),
        ],
      ),
      clipBehavior: Clip.antiAlias,
      child: canArt
          ? ClipRRect(
              borderRadius: coverRadius,
              child: SizedBox.expand(
                child: artImage(artUrl!, size: coverDim),
              ),
            )
          : Center(
              child: Icon(
                Icons.album_rounded,
                size: coverDim * 0.42,
                color: cs.onPrimary,
              ),
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final cs = t.colorScheme;
    final album = _album;

    if (_loading) {
      final seedArtist = widget.seedTrack.artist.trim();
      return ListView(
        padding: const EdgeInsets.fromLTRB(22, 8, 22, 32),
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: _DesktopBackPill(
              onTap: () {
                tick();
                widget.nav.goBack();
              },
            ),
          ),
          const SizedBox(height: 16),
          LayoutBuilder(
            builder: (context, c) {
              final compact = c.maxWidth < 600;
              final coverDim = compact ? 128.0 : 168.0;
              final coverRadius = BorderRadius.circular(compact ? 22 : 26);
              final coverWidget = _buildAlbumCover(
                cs,
                artUrl: widget.seedTrack.artwork,
                coverDim: coverDim,
                coverRadius: coverRadius,
              );
              final metaSkeleton = FlowTextVeil(
                padX: 26,
                padY: 14,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      tr('Альбом').toUpperCase(),
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 1.0,
                        color: cs.primary,
                      ),
                    ),
                    const SizedBox(height: 10),
                    if (widget.catalogAlbum != null)
                      Text(
                        widget.catalogAlbum!.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: t.textTheme.headlineMedium?.copyWith(
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.6,
                        ),
                      )
                    else
                      Container(
                        width: compact ? 200 : 280,
                        height: 30,
                        decoration: BoxDecoration(
                          color: cs.onSurface.withValues(alpha: 0.10),
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                    if (seedArtist.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      _DesktopInlineArtistLink(
                        artist: seedArtist,
                        onTap: () => _openSeedArtist(seedArtist),
                      ),
                    ],
                  ],
                ),
              );

              if (compact) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    coverWidget,
                    const SizedBox(height: 16),
                    metaSkeleton,
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  coverWidget,
                  const SizedBox(width: 24),
                  Expanded(child: metaSkeleton),
                ],
              );
            },
          ),
          const Padding(
            padding: EdgeInsets.all(56),
            child: Center(child: PolyLiquidLoader()),
          ),
        ],
      );
    }

    if (album == null) {
      final hasArtist = widget.seedTrack.artist.trim().isNotEmpty;
      return ListView(
        padding: const EdgeInsets.fromLTRB(22, 8, 22, 32),
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: _DesktopBackPill(
              onTap: () {
                tick();
                widget.nav.goBack();
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 56, horizontal: 16),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 460),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _buildAlbumCover(
                      cs,
                      artUrl: widget.seedTrack.artwork,
                      coverDim: 120,
                      coverRadius: BorderRadius.circular(22),
                    ),
                    const SizedBox(height: 20),
                    Text(
                      tr('Альбом не найден'),
                      textAlign: TextAlign.center,
                      style: t.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      tr('Похоже, этот трек выпущен отдельно или без привязки к альбому'),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 14,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 22),
                    Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      alignment: WrapAlignment.center,
                      children: [
                        if (hasArtist)
                          FilledButton.icon(
                            style: FilledButton.styleFrom(
                              minimumSize: const Size(0, 42),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 18,
                              ),
                              shape: const StadiumBorder(),
                            ),
                            onPressed: () =>
                                _openSeedArtist(widget.seedTrack.artist),
                            icon: const Icon(Icons.person_rounded, size: 18),
                            label: Text(tr('Открыть исполнителя')),
                          ),
                        FilledButton.tonalIcon(
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(0, 42),
                            padding: const EdgeInsets.symmetric(horizontal: 18),
                            shape: const StadiumBorder(),
                          ),
                          onPressed: _searchSeedInApp,
                          icon: const Icon(Icons.search_rounded, size: 18),
                          label: Text(tr('Найти в поиске')),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    TextButton.icon(
                      onPressed: () {
                        tick();
                        _startLoad(forceRefresh: true);
                      },
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: Text(tr('Повторить')),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      );
    }

    final tracks = album.tracks;
    final durStr = _formatTotalDuration(tracks);
    final metaLine = [
      tracksWordShare(tracks.length),
      if (durStr.isNotEmpty) durStr,
    ].join(' · ');
    final artUrl = album.artwork ??
        (tracks.isNotEmpty ? tracks.first.artwork : null) ??
        widget.seedTrack.artwork;
    final hasArtist = album.artist.trim().isNotEmpty;
    final heroArt =
        (album.artwork != null && album.artwork!.isNotEmpty)
            ? album.artwork
            : artUrl;

    return ListView(
      padding: const EdgeInsets.fromLTRB(22, 8, 22, 32),
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: _DesktopBackPill(
            onTap: () {
              tick();
              widget.nav.goBack();
            },
          ),
        ),
        const SizedBox(height: 16),
        LayoutBuilder(
          builder: (context, c) {
            final compact = c.maxWidth < 600;
            final coverDim = compact ? 128.0 : 156.0;
            final coverRadius = BorderRadius.circular(12);
            final coverWidget = _buildAlbumCover(
              cs,
              artUrl: artUrl,
              coverDim: coverDim,
              coverRadius: coverRadius,
            );

            final body = Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                FlowTextVeil(
                  padX: 26,
                  padY: 14,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        album.kicker.toUpperCase(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1.0,
                          color: cs.primary,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        album.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: t.textTheme.headlineLarge?.copyWith(
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.8,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (hasArtist) ...[
                            _DesktopInlineArtistLink(
                              artist: album.artist,
                              onTap: () => _openSeedArtist(
                                album.artist,
                                source: album.source,
                              ),
                            ),
                            if (metaLine.isNotEmpty)
                              Text(
                                '·',
                                style: TextStyle(
                                  fontSize: 14,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                          ],
                          if (metaLine.isNotEmpty)
                            Text(
                              metaLine,
                              style: TextStyle(
                                fontSize: 14,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 14),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    _HeroPlayCircleButton(
                      enabled: tracks.isNotEmpty,
                      onPressed: () {
                        tick();
                        _safeAudio()?.playList(tracks, 0, shuffle: false);
                      },
                    ),
                    _HeroTonalIconButton(
                      tooltip: tr('Вперемешку'),
                      icon: Icons.shuffle_rounded,
                      enabled: tracks.isNotEmpty,
                      onPressed: () {
                        tick();
                        _safeAudio()?.playList(tracks, 0, shuffle: true);
                      },
                    ),
                    Builder(
                      builder: (ctx) {
                        final isDark =
                            Theme.of(ctx).brightness == Brightness.dark;
                        final ink =
                            isDark ? Colors.white : const Color(0xFF101012);
                        final disabled = tracks.isEmpty || _saving;
                        final saved = _savedPlaylistId != null;
                        return Material(
                          color: saved
                              ? ink.withValues(alpha: isDark ? 0.14 : 0.10)
                              : ink.withValues(alpha: isDark ? 0.055 : 0.045),
                          shape: StadiumBorder(
                            side: BorderSide(
                              color: ink.withValues(alpha: saved ? 0.24 : 0.11),
                              width: 1,
                            ),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            onTap: disabled ? null : () => _saveAsPlaylist(album),
                            child: SizedBox(
                              height: 38,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 15,
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (_saving)
                                      const SizedBox.square(
                                        dimension: 15,
                                        child: PolyLiquidLoader(strokeWidth: 2),
                                      )
                                    else
                                      Icon(
                                        saved
                                            ? Icons.check_rounded
                                            : Icons.playlist_add_rounded,
                                        size: 17,
                                        color: ink.withValues(
                                          alpha: disabled ? 0.34 : 0.88,
                                        ),
                                      ),
                                    const SizedBox(width: 7),
                                    Text(
                                      _saving
                                          ? tr('Сохраняю…')
                                          : (saved
                                              ? '${tr('Сохранено')} · ${tr('Открыть')}'
                                              : tr('Сохранить как плейлист')),
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w500,
                                        color: ink.withValues(
                                          alpha: disabled ? 0.34 : 0.90,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                ),
              ],
            );

            if (compact) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  coverWidget,
                  const SizedBox(height: 16),
                  body,
                ],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                coverWidget,
                const SizedBox(width: 24),
                Expanded(child: body),
              ],
            );
          },
        ),
        const SizedBox(height: 22),
        if (tracks.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 42),
            child: Center(
              child: Text(
                tr('В альбоме нет треков'),
                style: TextStyle(color: cs.onSurfaceVariant),
              ),
            ),
          )
        else ...[
          _DesktopTrackTableHeader(cs: cs),
          const SizedBox(height: 2),
          for (var i = 0; i < tracks.length; i++)
            _cascadeTrackRow(
              i,
              _DesktopTrackRow(
                displayNumber: i + 1,
                track: tracks[i],
                showArt: true,
                fallbackArt: heroArt,
                isCurrent: _isTrackCurrent(tracks[i]),
                isPlaying: _isTrackPlaying(tracks[i]),
                isLiked: _isTrackLiked(tracks[i]),
                onPlay: () => _playListAt(tracks, i),
                onPlayPause: () => _togglePlayOrStart(tracks, i),
                onToggleLike: () => _toggleFav(tracks[i]),
                onArtistTap: tracks[i].artist.trim().isEmpty
                    ? null
                    : () {
                        tick();
                        widget.nav.openArtistView(
                          tracks[i].artist,
                          source: tracks[i].source,
                        );
                      },
                onMenu: () {
                  tick();
                  showTrackMenu(context, tracks[i]);
                },
              ),
            ),
        ],
      ],
    );
  }
}

class _DesktopInlineArtistLink extends StatefulWidget {
  const _DesktopInlineArtistLink({
    required this.artist,
    required this.onTap,
  });

  final String artist;
  final VoidCallback onTap;

  @override
  State<_DesktopInlineArtistLink> createState() =>
      _DesktopInlineArtistLinkState();
}

class _DesktopInlineArtistLinkState extends State<_DesktopInlineArtistLink> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Text(
          widget.artist,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 14.5,
            fontWeight: FontWeight.w700,
            color: _hovered ? cs.primary : cs.onSurface,
            decoration:
                _hovered ? TextDecoration.underline : TextDecoration.none,
            decorationColor: cs.primary,
          ),
        ),
      ),
    );
  }
}

// ═══════════════════════════════════════════════════════════════════════════
// Shared Desktop Table & Action Widgets
// ═══════════════════════════════════════════════════════════════════════════

Widget _cascadeTrackRow(int idx, Widget row) =>
    idx < 12 ? DesktopCascadeItem(index: 2 + idx, child: row) : row;

class _DesktopBackPill extends StatelessWidget {
  const _DesktopBackPill({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? Colors.white : const Color(0xFF101012);
    return Material(
      color: ink.withValues(alpha: isDark ? 0.055 : 0.045),
      shape: StadiumBorder(
        side: BorderSide(color: ink.withValues(alpha: 0.11), width: 1),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: 32,
          child: Padding(
            padding: const EdgeInsets.only(left: 10, right: 13),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  Icons.arrow_back_rounded,
                  size: 15.5,
                  color: ink.withValues(alpha: 0.86),
                ),
                const SizedBox(width: 6),
                Text(
                  tr('Назад'),
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w500,
                    color: ink.withValues(alpha: 0.88),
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

class _HeroPlayCircleButton extends StatelessWidget {
  const _HeroPlayCircleButton({
    required this.enabled,
    required this.onPressed,
  });

  final bool enabled;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = enabled
        ? (isDark ? Colors.white : const Color(0xFF101012))
        : (isDark
            ? Colors.white.withValues(alpha: 0.10)
            : const Color(0xFF101012).withValues(alpha: 0.08));
    final fg = enabled
        ? (isDark ? Colors.black : Colors.white)
        : (isDark
            ? Colors.white.withValues(alpha: 0.34)
            : const Color(0xFF101012).withValues(alpha: 0.34));
    return Material(
      color: bg,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: enabled ? onPressed : null,
        child: SizedBox(
          height: 38,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 18),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.play_arrow_rounded, size: 18.5, color: fg),
                const SizedBox(width: 6),
                Text(
                  tr('Слушать'),
                  style: TextStyle(
                    fontSize: 13.2,
                    fontWeight: FontWeight.w600,
                    color: fg,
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

class _HeroTonalIconButton extends StatelessWidget {
  const _HeroTonalIconButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.enabled = true,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onPressed;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? Colors.white : const Color(0xFF101012);
    return Tooltip(
      message: tooltip,
      child: Material(
        color: ink.withValues(alpha: isDark ? 0.055 : 0.045),
        shape: CircleBorder(
          side: BorderSide(color: ink.withValues(alpha: 0.11), width: 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: enabled ? onPressed : null,
          child: SizedBox.square(
            dimension: 38,
            child: Center(
              child: Icon(
                icon,
                size: 18,
                color: ink.withValues(alpha: enabled ? 0.86 : 0.30),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DesktopTrackTableHeader extends StatelessWidget {
  const _DesktopTrackTableHeader({required this.cs});

  final ColorScheme cs;

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
      fontSize: 11.5,
      fontWeight: FontWeight.w700,
      letterSpacing: 0.8,
      color: cs.onSurfaceVariant.withValues(alpha: 0.72),
    );
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 4, 10, 8),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.20)),
        ),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 34,
            child: Text('#', textAlign: TextAlign.center, style: style),
          ),
          const SizedBox(width: 10),
          Expanded(child: Text(tr('Название').toUpperCase(), style: style)),
          const SizedBox(width: 40),
          SizedBox(
            width: 52,
            child: Align(
              alignment: Alignment.centerRight,
              child: Icon(
                Icons.schedule_rounded,
                size: 15,
                color: cs.onSurfaceVariant.withValues(alpha: 0.72),
              ),
            ),
          ),
          const SizedBox(width: 38),
        ],
      ),
    );
  }
}

class _DesktopTrackRow extends StatefulWidget {
  const _DesktopTrackRow({
    required this.displayNumber,
    required this.track,
    required this.isCurrent,
    required this.isPlaying,
    required this.isLiked,
    required this.onPlay,
    required this.onPlayPause,
    required this.onToggleLike,
    this.onArtistTap,
    required this.onMenu,
    this.showArt = true,
    this.fallbackArt,
  });

  final int displayNumber;
  final Track track;
  final bool isCurrent;
  final bool isPlaying;
  final bool isLiked;
  final VoidCallback onPlay;
  final VoidCallback onPlayPause;
  final VoidCallback onToggleLike;
  final VoidCallback? onArtistTap;
  final VoidCallback onMenu;
  final bool showArt;
  final String? fallbackArt;

  @override
  State<_DesktopTrackRow> createState() => _DesktopTrackRowState();
}

class _DesktopTrackRowState extends State<_DesktopTrackRow> {
  bool _hovered = false;
  bool _artistHovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = widget.track;
    final durStr = _fmtSec(t.durationSec);
    final hasArtist = t.artist.trim().isNotEmpty;
    final artUrl = (t.artwork != null && t.artwork!.isNotEmpty)
        ? t.artwork
        : widget.fallbackArt;
    final canArt = _canLoadArtUrl(artUrl);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onSecondaryTapDown: (_) => widget.onMenu(),
        child: FlowTrackRowHighlight(
          active: widget.isCurrent,
          hovered: _hovered,
          showBottomHairline: true,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: widget.onPlay,
              hoverColor: Colors.transparent,
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: widget.showArt ? 7 : 9,
                ),
              child: Row(
                children: [
                  SizedBox(
                    width: 34,
                    height: 34,
                    child: Center(
                      child: _hovered
                          ? IconButton(
                              style: IconButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                fixedSize: const Size.square(32),
                                minimumSize: const Size.square(32),
                                padding: EdgeInsets.zero,
                              ),
                              onPressed: widget.onPlayPause,
                              icon: Icon(
                                widget.isPlaying
                                    ? Icons.pause_rounded
                                    : Icons.play_arrow_rounded,
                                size: 20,
                                color: widget.isCurrent
                                    ? cs.primary
                                    : cs.onSurface,
                              ),
                            )
                          : widget.isCurrent
                              ? Icon(
                                  widget.isPlaying
                                      ? Icons.graphic_eq_rounded
                                      : Icons.pause_rounded,
                                  size: 18,
                                  color: cs.primary,
                                )
                              : Text(
                                  '${widget.displayNumber}',
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: cs.onSurfaceVariant,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  if (widget.showArt) ...[
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: SizedBox.square(
                        dimension: 42,
                        child: canArt
                            ? artImage(artUrl!, size: 42)
                            : ColoredBox(
                                color: cs.surfaceContainerHigh,
                                child: Icon(
                                  Icons.music_note_rounded,
                                  size: 20,
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                      ),
                    ),
                    const SizedBox(width: 12),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          t.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14.5,
                            fontWeight: widget.isCurrent
                                ? FontWeight.w800
                                : FontWeight.w600,
                            color: widget.isCurrent ? cs.primary : cs.onSurface,
                          ),
                        ),
                        const SizedBox(height: 2),
                        if (hasArtist && widget.onArtistTap != null)
                          MouseRegion(
                            cursor: SystemMouseCursors.click,
                            onEnter: (_) =>
                                setState(() => _artistHovered = true),
                            onExit: (_) =>
                                setState(() => _artistHovered = false),
                            child: GestureDetector(
                              onTap: widget.onArtistTap,
                              child: Text(
                                t.artist,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 12.5,
                                  color: _artistHovered
                                      ? cs.onSurface
                                      : cs.onSurfaceVariant,
                                  decoration: _artistHovered
                                      ? TextDecoration.underline
                                      : TextDecoration.none,
                                ),
                              ),
                            ),
                          )
                        else if (hasArtist)
                          Text(
                            t.artist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: cs.onSurfaceVariant,
                            ),
                          )
                        else
                          Text(
                            tr('Неизвестный'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12.5,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                  ),
                  SizedBox(
                    width: 40,
                    child: AnimatedOpacity(
                      duration: const Duration(milliseconds: 120),
                      opacity: (widget.isLiked || _hovered) ? 1.0 : 0.0,
                      child: IconButton(
                        style: IconButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          fixedSize: const Size.square(34),
                          minimumSize: const Size.square(34),
                          padding: EdgeInsets.zero,
                        ),
                        tooltip: widget.isLiked
                            ? tr('Убрать из любимого')
                            : tr('В любимые'),
                        onPressed: widget.onToggleLike,
                        icon: Icon(
                          widget.isLiked
                              ? Icons.favorite_rounded
                              : Icons.favorite_border_rounded,
                          size: 18,
                          color: widget.isLiked
                              ? cs.primary
                              : cs.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 52,
                    child: Text(
                      durStr,
                      textAlign: TextAlign.right,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: widget.isCurrent
                            ? cs.primary
                            : cs.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  SizedBox(
                    width: 34,
                    child: AnimatedOpacity(
                      duration: const Duration(milliseconds: 120),
                      opacity: _hovered ? 1.0 : 0.45,
                      child: IconButton(
                        style: IconButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          fixedSize: const Size.square(32),
                          minimumSize: const Size.square(32),
                          padding: EdgeInsets.zero,
                        ),
                        tooltip: tr('Ещё'),
                        onPressed: widget.onMenu,
                        icon: Icon(
                          Icons.more_horiz_rounded,
                          size: 19,
                          color: cs.onSurfaceVariant,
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
      ),
    );
  }
}
