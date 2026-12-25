// Mobile full-page (`WaveCollectionPage`), Desktop inline view
// (`DesktopWaveCollectionView`), and shared cover collage widget
// (`WaveCollectionArtwork`) for curated «Моя волна» collections.
import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;

import 'art.dart' show artImage;
import 'artist_page.dart' show showTrackMenu;
import 'audio.dart' show PolyAudioHandler;
import 'desktop/desktop_motion.dart' show DesktopCascadeItem, DesktopTapScale;
import 'desktop/desktop_theme_tokens.dart' show DesktopNavController, DesktopTokens;
import 'flow_surface.dart'
    show FlowHalftoneCornerAccent, FlowPlasmaTarget, FlowSurfaceCanvas, FlowSurfaceMode;
import 'i18n.dart' show tr;
import 'main.dart' show MiniPlayer, TrackGroup, audio;
import 'player_extras.dart' show favoritesVersion;
import 'responsive.dart' show ScreenLayout;
import 'selection.dart' show WithSelection;
import 'settings_page.dart' show tick;
import 'silk_wave.dart' show PolySilkWave;
import 'shared_playlist_page.dart' show tracksWordShare;
import 'smart_wave.dart' show toggleTrackFavoriteWithWave;
import 'src/rust/api/core.dart' show Track;
import 'src/rust/api/library.dart' show favorites;
import 'theme.dart' show isFlowSurfacePreset, isLavaGlassPreset;
import 'wave_collections.dart'
    show
        WaveCollection,
        extractCollectionArtworks,
        invalidateDailyMixCache,
        peekDailyCachedMix,
        saveCollectionAsPlaylistWithResult,
        waveMixesCacheVersion;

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

PolyAudioHandler? _safeAudio() {
  try {
    return audio;
  } catch (_) {
    return null;
  }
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
    return tr('{h} ч {m} мин')
        .replaceAll('{h}', '$h')
        .replaceAll('{m}', '$m');
  }
  return tr('{m} мин').replaceAll('{m}', '$m');
}

// ───────────────────────── Shared Collage / Gradient Artwork ─────────────────────────

/// Renders a curated collection cover: 2×2 cover collage with active-theme
/// surface dividers when 4 artworks are available, clean cover when 1..3 are
/// available, or a subtle theme-tonal emblem while loading/offline.
class WaveCollectionArtwork extends StatelessWidget {
  const WaveCollectionArtwork({
    super.key,
    required this.collection,
    this.tracks = const [],
    required this.size,
    this.borderRadius = 22.0,
    this.showCornerEmblem = false,
  });

  final WaveCollection collection;
  final List<Track> tracks;
  final double size;
  final double borderRadius;
  final bool showCornerEmblem;

  List<String> _resolveArtworks() {
    final fromTracks = extractCollectionArtworks(tracks, max: 4);
    final raw = fromTracks.isNotEmpty
        ? fromTracks
        : (collection.artworks.isNotEmpty
            ? collection.artworks
            : extractCollectionArtworks(collection.seedTracks, max: 4));
    return [
      for (final u in raw)
        if (_canLoadArtUrl(u)) u,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final arts = _resolveArtworks();
    final r = BorderRadius.circular(borderRadius);
    final dividerSurface = cs.surfaceContainerLow;

    Widget content;
    if (arts.isNotEmpty && (isLavaGlassPreset() || isFlowSurfacePreset())) {
      // Unified single full-bleed cover (not sliced into 4 collage squares).
      content = artImage(arts.first, size: size);
    } else if (arts.length >= 4) {
      final cellSize = size / 2;
      content = Column(
        children: [
          Expanded(
            child: Row(
              children: [
                Expanded(child: artImage(arts[0], size: cellSize)),
                const SizedBox(width: 1.5),
                Expanded(child: artImage(arts[1], size: cellSize)),
              ],
            ),
          ),
          const SizedBox(height: 1.5),
          Expanded(
            child: Row(
              children: [
                Expanded(child: artImage(arts[2], size: cellSize)),
                const SizedBox(width: 1.5),
                Expanded(child: artImage(arts[3], size: cellSize)),
              ],
            ),
          ),
        ],
      );
    } else if (arts.isNotEmpty) {
      content = artImage(arts.first, size: size);
    } else {
      final fallbackEnd = Color.alphaBlend(
        cs.primary.withValues(alpha: 0.24),
        cs.surfaceContainerHigh,
      );
      content = DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [cs.surfaceContainerHighest, fallbackEnd],
          ),
        ),
        child: Center(
          child: Icon(
            collection.icon,
            size: (size * 0.28).clamp(20.0, 42.0),
            color: cs.onSurfaceVariant,
          ),
        ),
      );
    }

    return ClipRRect(
      borderRadius: r,
      child: SizedBox.square(
        dimension: size,
        child: ColoredBox(color: dividerSurface, child: content),
      ),
    );
  }
}

// ───────────────────────── Mobile Full Page ─────────────────────────

/// Material 3 Expressive full-screen view for a [WaveCollection] on Mobile.
class WaveCollectionPage extends StatefulWidget {
  const WaveCollectionPage({super.key, required this.collection});

  final WaveCollection collection;

  @override
  State<WaveCollectionPage> createState() => _WaveCollectionPageState();
}

class _WaveCollectionPageState extends State<WaveCollectionPage> {
  List<Track> _tracks = const [];
  bool _loading = false;
  bool _saving = false;
  bool _saved = false;

  @override
  void initState() {
    super.initState();
    waveMixesCacheVersion.addListener(_onMixCacheUpdated);
    _tracks = List<Track>.of(widget.collection.seedTracks);
    if (_tracks.isEmpty) {
      unawaited(_load());
    } else if (widget.collection.needsRefresh) {
      // Stale-while-revalidate: render cached tracks on frame 0 while silently refreshing.
      unawaited(widget.collection.loader().catchError((_) => const <Track>[]));
    }
  }

  @override
  void dispose() {
    waveMixesCacheVersion.removeListener(_onMixCacheUpdated);
    super.dispose();
  }

  void _onMixCacheUpdated() {
    unawaited(() async {
      final fresh = await peekDailyCachedMix(widget.collection.id);
      if (mounted && fresh.isNotEmpty) {
        setState(() => _tracks = fresh);
      }
    }());
  }

  Future<void> _load({bool refresh = false}) async {
    if (_loading) return;
    setState(() => _loading = true);
    try {
      if (refresh) {
        await invalidateDailyMixCache(widget.collection.id);
      }
      final loaded = await widget.collection.loader();
      if (!mounted) return;
      setState(() {
        if (loaded.isNotEmpty || _tracks.isEmpty) {
          _tracks = loaded;
        }
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _playAt(int index, {bool shuffle = false}) {
    if (_tracks.isEmpty) return;
    tick();
    _safeAudio()?.playList(
      _tracks,
      index,
      shuffle: shuffle,
      more: widget.collection.more,
      wave: widget.collection.isWave,
    );
  }

  Future<void> _saveAsPlaylist() async {
    if (_saving || _tracks.isEmpty) return;
    tick();
    setState(() => _saving = true);
    final res = await saveCollectionAsPlaylistWithResult(
      context,
      widget.collection.title,
      _tracks,
    );
    if (!mounted) return;
    setState(() {
      _saving = false;
      if (res != null) _saved = true;
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final layout = ScreenLayout.of(context);
    final hPad = layout.horizontalPadding;
    final compact = layout.width < 360;
    final col = widget.collection;
    final durStr = _formatTotalDuration(_tracks);
    final metaParts = <String>[
      if (_tracks.isNotEmpty) tracksWordShare(_tracks.length),
      if (durStr.isNotEmpty) durStr,
    ];
    final coverDim = layout.isSplitOrShort
        ? 104.0
        : (compact ? 116.0 : 148.0);
    final expandedH = layout.isSplitOrShort
        ? 212.0
        : (compact ? 256.0 : 292.0);

    final flow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
    final ink2 = ink.withValues(alpha: isDark ? 0.62 : 0.60);
    final hairline = ink.withValues(alpha: isDark ? 0.13 : 0.11);
    final ctaBg = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
    final ctaFg = isDark ? const Color(0xFF050506) : const Color(0xFFF4F3EE);

    final heroTop = Color.alphaBlend(
      cs.primary.withValues(alpha: 0.22),
      cs.surfaceContainerHigh,
    );
    final heroMid = Color.alphaBlend(
      cs.primary.withValues(alpha: 0.08),
      cs.surfaceContainer,
    );

    return Scaffold(
      backgroundColor: flow ? flowBg : cs.surface,
      bottomNavigationBar: const SafeArea(
        top: false,
        child: Column(mainAxisSize: MainAxisSize.min, children: [MiniPlayer()]),
      ),
      body: WithSelection(
        allTracks: () => _tracks,
        builder: (context, sel) => RefreshIndicator(
          onRefresh: () => _load(refresh: true),
          child: CustomScrollView(
            physics: const AlwaysScrollableScrollPhysics(),
            slivers: [
              SliverAppBar(
                pinned: true,
                expandedHeight: expandedH,
                backgroundColor: flow ? flowBg : cs.surface,
                surfaceTintColor: flow ? Colors.transparent : null,
                foregroundColor: flow ? ink : cs.onSurface,
                title: Text(
                  col.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w800),
                ),
                flexibleSpace: FlexibleSpaceBar(
                  collapseMode: CollapseMode.pin,
                  background: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (flow)
                        ColoredBox(color: flowBg)
                      else
                        DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: LinearGradient(
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                              colors: [
                                heroTop,
                                heroMid,
                                cs.surface,
                              ],
                              stops: const [0.0, 0.58, 1.0],
                            ),
                          ),
                        ),
                      if (flow)
                        IgnorePointer(
                          child: FlowSurfaceCanvas(
                            mode: FlowSurfaceMode.halftoneWave,
                            isLight: !isDark,
                            plasmaTarget: const FlowPlasmaTarget(
                              centerX: 0.86,
                              centerY: 0.34,
                              spread: 0.72,
                              intensity: 0.68,
                              paletteMix: 0.55,
                              safeLeftPx: 210.0,
                              minSafeLeft: 0.52,
                              maxSafeLeft: 0.70,
                            ),
                          ),
                        ),
                      SafeArea(
                        bottom: false,
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(hPad, 52, hPad, 16),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              DecoratedBox(
                                decoration: BoxDecoration(
                                  borderRadius: BorderRadius.circular(
                                    flow ? 10 : (compact ? 18 : 22),
                                  ),
                                  border: flow
                                      ? Border.all(color: hairline, width: 1)
                                      : null,
                                  boxShadow: flow
                                      ? null
                                      : const [
                                          BoxShadow(
                                            color: Color(0x66000000),
                                            blurRadius: 22,
                                            offset: Offset(0, 10),
                                          ),
                                        ],
                                ),
                                child: WaveCollectionArtwork(
                                  collection: col,
                                  tracks: _tracks,
                                  size: coverDim,
                                  borderRadius: flow ? 10 : (compact ? 18 : 22),
                                ),
                              ),
                              SizedBox(width: compact ? 12 : 16),
                              Expanded(
                                child: Column(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      col.kicker.toUpperCase(),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w700,
                                        letterSpacing: 1.2,
                                        color: flow ? ink2 : cs.primary,
                                      ),
                                    ),
                                    const SizedBox(height: 6),
                                    Text(
                                      col.title,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: compact ? 20 : 24,
                                        height: 1.10,
                                        fontWeight: FontWeight.w800,
                                        letterSpacing: -0.4,
                                        color: flow ? ink : cs.onSurface,
                                      ),
                                    ),
                                    const SizedBox(height: 5),
                                    Text(
                                      col.subtitle,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: compact ? 12 : 13,
                                        color: flow ? ink2 : cs.onSurfaceVariant,
                                      ),
                                    ),
                                    if (metaParts.isNotEmpty) ...[
                                      const SizedBox(height: 6),
                                      Text(
                                        metaParts.join(' · '),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: (flow ? ink2 : cs.onSurfaceVariant)
                                              .withValues(alpha: 0.85),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.fromLTRB(hPad, 12, hPad, 14),
                  child: Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          style: FilledButton.styleFrom(
                            minimumSize: Size.fromHeight(compact ? 42 : 46),
                            backgroundColor: flow ? ctaBg : null,
                            foregroundColor: flow ? ctaFg : null,
                            shape: const StadiumBorder(),
                            padding: EdgeInsets.symmetric(
                              horizontal: compact ? 10 : 16,
                            ),
                          ),
                          onPressed: _tracks.isEmpty ? null : () => _playAt(0),
                          icon: const Icon(Icons.play_arrow_rounded),
                          label: Text(
                            tr('Слушать'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: FilledButton.tonalIcon(
                          style: FilledButton.styleFrom(
                            minimumSize: Size.fromHeight(compact ? 42 : 46),
                            backgroundColor: flow ? flowBg : null,
                            foregroundColor: flow ? ink : null,
                            side: flow ? BorderSide(color: hairline) : null,
                            shape: const StadiumBorder(),
                            padding: EdgeInsets.symmetric(
                              horizontal: compact ? 10 : 16,
                            ),
                          ),
                          onPressed: _tracks.isEmpty
                              ? null
                              : () => _playAt(0, shuffle: true),
                          icon: const Icon(Icons.shuffle_rounded),
                          label: Text(
                            tr('Перемешать'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton.filledTonal(
                        tooltip: _saved
                            ? tr('Сохранено')
                            : tr('Сохранить как плейлист'),
                        style: IconButton.styleFrom(
                          fixedSize: Size.square(compact ? 42 : 46),
                          minimumSize: Size.square(compact ? 42 : 46),
                          padding: EdgeInsets.zero,
                          backgroundColor: flow ? (_saved ? ctaBg : flowBg) : null,
                          foregroundColor: flow ? (_saved ? ctaFg : ink) : null,
                          side: flow ? BorderSide(color: _saved ? ctaBg : hairline) : null,
                        ),
                        onPressed:
                            (_tracks.isEmpty || _saving) ? null : _saveAsPlaylist,
                        icon: _saving
                            ? SizedBox.square(
                                dimension: 18,
                                child: PolyLiquidLoader(
                                  strokeWidth: 2,
                                  color: flow ? ink : null,
                                ),
                              )
                            : Icon(
                                _saved
                                    ? Icons.check_rounded
                                    : Icons.library_add_rounded,
                                size: 20,
                              ),
                      ),
                    ],
                  ),
                ),
              ),
              if (_loading && _tracks.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const PolyLiquidLoader(),
                        const SizedBox(height: 12),
                        Text(
                          tr('Подбираем треки…'),
                          style: TextStyle(color: cs.onSurfaceVariant),
                        ),
                      ],
                    ),
                  ),
                )
              else if (_tracks.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(col.icon, size: 44, color: cs.outline),
                          const SizedBox(height: 12),
                          Text(
                            tr('В подборке пока нет треков'),
                            textAlign: TextAlign.center,
                            style: TextStyle(color: cs.onSurfaceVariant),
                          ),
                          const SizedBox(height: 14),
                          FilledButton.tonalIcon(
                            onPressed: () => _load(refresh: true),
                            icon: const Icon(Icons.refresh_rounded, size: 18),
                            label: Text(tr('Повторить')),
                          ),
                        ],
                      ),
                    ),
                  ),
                )
              else
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(
                    hPad,
                    0,
                    hPad,
                    sel.active ? 96 : 32,
                  ),
                  sliver: TrackGroup(
                    sliver: true,
                    tracks: _tracks,
                    selection: sel,
                    onPlay: (i) => _playAt(i),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

// ───────────────────────── Desktop Inline View ─────────────────────────

/// Desktop inline collection view matching `DesktopSharedPlaylistView` aesthetic
/// with full Classic and Glass theme support via [DesktopTokens].
class DesktopWaveCollectionView extends StatefulWidget {
  const DesktopWaveCollectionView({
    super.key,
    required this.nav,
    required this.collection,
  });

  final DesktopNavController nav;
  final WaveCollection collection;

  @override
  State<DesktopWaveCollectionView> createState() =>
      _DesktopWaveCollectionViewState();
}

class _DesktopWaveCollectionViewState extends State<DesktopWaveCollectionView> {
  List<Track> _tracks = const [];
  Set<String> _likedKeys = const {};
  bool _loading = false;
  int _loadGen = 0;
  bool _saving = false;
  String? _savedPlaylistId;

  String? _playingUrl;
  bool _isPlaying = false;
  StreamSubscription<MediaItem?>? _mediaSub;
  StreamSubscription<bool>? _playSub;

  @override
  void initState() {
    super.initState();
    favoritesVersion.addListener(_loadLikedKeys);
    waveMixesCacheVersion.addListener(_onMixCacheUpdated);
    _syncAudio();
    _hookAudio();
    unawaited(_loadLikedKeys());
    _initForCollection();
  }

  @override
  void didUpdateWidget(covariant DesktopWaveCollectionView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.collection.id != widget.collection.id ||
        oldWidget.collection.title != widget.collection.title) {
      _loadGen++;
      _loading = false;
      _savedPlaylistId = null;
      _saving = false;
      _initForCollection();
    }
  }

  @override
  void dispose() {
    favoritesVersion.removeListener(_loadLikedKeys);
    waveMixesCacheVersion.removeListener(_onMixCacheUpdated);
    _mediaSub?.cancel();
    _playSub?.cancel();
    super.dispose();
  }

  void _onMixCacheUpdated() {
    final colId = widget.collection.id;
    unawaited(() async {
      final fresh = await peekDailyCachedMix(colId);
      if (mounted && widget.collection.id == colId && fresh.isNotEmpty) {
        setState(() => _tracks = fresh);
      }
    }());
  }

  void _initForCollection() {
    _tracks = List<Track>.of(widget.collection.seedTracks);
    if (_tracks.isEmpty) {
      unawaited(_loadTracks());
    } else if (widget.collection.needsRefresh) {
      // Stale-while-revalidate: show cached tracks on frame 0 while silently upgrading.
      unawaited(widget.collection.loader().catchError((_) => const <Track>[]));
    }
  }

  void _syncAudio() {
    final h = _safeAudio();
    _playingUrl = h?.current?.url;
    _isPlaying = h?.player.playing ?? false;
  }

  void _hookAudio() {
    final h = _safeAudio();
    if (h == null) return;
    _mediaSub = h.mediaItem.listen((_) {
      if (mounted) setState(_syncAudio);
    });
    _playSub = h.player.playingStream.listen((_) {
      if (mounted) setState(_syncAudio);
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

  Future<void> _loadTracks({bool refresh = false}) async {
    if (_loading) return;
    final gen = ++_loadGen;
    final col = widget.collection;
    setState(() => _loading = true);
    try {
      if (refresh) {
        await invalidateDailyMixCache(col.id);
      }
      final list = await col.loader();
      if (!mounted || gen != _loadGen || widget.collection.id != col.id) return;
      setState(() {
        if (list.isNotEmpty || _tracks.isEmpty) {
          _tracks = list;
        }
        if (refresh) _savedPlaylistId = null;
      });
    } catch (_) {
      // Leave existing tracks or empty state without spinning indefinitely.
    } finally {
      if (mounted && gen == _loadGen) {
        setState(() => _loading = false);
      }
    }
  }

  bool _isTrackCurrent(Track t) => _playingUrl != null && _playingUrl == t.url;
  bool _isTrackPlaying(Track t) => _isTrackCurrent(t) && _isPlaying;
  bool _isTrackLiked(Track t) => _likedKeys.contains('${t.source}:${t.id}');

  bool get _isCollectionPlaying =>
      _isPlaying &&
      _playingUrl != null &&
      _tracks.any((t) => t.url == _playingUrl);

  void _playAt(int index, {bool shuffle = false}) {
    if (_tracks.isEmpty) return;
    tick();
    _safeAudio()?.playList(
      _tracks,
      index,
      shuffle: shuffle,
      more: widget.collection.more,
      wave: widget.collection.isWave,
    );
  }

  void _toggleHeroPlay() {
    final h = _safeAudio();
    if (h == null || _tracks.isEmpty) return;
    tick();
    if (_isCollectionPlaying) {
      h.pause();
    } else if (_playingUrl != null && _tracks.any((t) => t.url == _playingUrl)) {
      h.play();
    } else {
      _playAt(0);
    }
  }

  void _toggleTrackPlay(int index) {
    final h = _safeAudio();
    if (h == null || index < 0 || index >= _tracks.length) return;
    tick();
    final t = _tracks[index];
    if (_isTrackCurrent(t)) {
      _isPlaying ? h.pause() : h.play();
    } else {
      _playAt(index);
    }
  }

  Future<void> _toggleLike(Track t) async {
    tick();
    final key = '${t.source}:${t.id}';
    final was = _likedKeys.contains(key);
    setState(() {
      _likedKeys = Set<String>.of(_likedKeys);
      was ? _likedKeys.remove(key) : _likedKeys.add(key);
    });
    try {
      final res = await toggleTrackFavoriteWithWave(t);
      favoritesVersion.value++;
      if (mounted) {
        setState(() {
          _likedKeys = Set<String>.of(_likedKeys);
          res ? _likedKeys.add(key) : _likedKeys.remove(key);
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _likedKeys = Set<String>.of(_likedKeys);
          was ? _likedKeys.add(key) : _likedKeys.remove(key);
        });
      }
    }
  }

  Future<void> _saveAsPlaylist() async {
    if (_savedPlaylistId != null) {
      tick();
      widget.nav.openPlaylist(_savedPlaylistId!);
      return;
    }
    if (_saving || _tracks.isEmpty) return;
    final gen = _loadGen;
    tick();
    setState(() => _saving = true);
    final created = await saveCollectionAsPlaylistWithResult(
      context,
      widget.collection.title,
      _tracks,
    );
    if (!mounted || gen != _loadGen) return;
    setState(() {
      _saving = false;
      if (created != null) _savedPlaylistId = created.id;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final cs = t.colorScheme;
    final col = widget.collection;
    final glass = DesktopTokens.isGlass();
    final durStr = _formatTotalDuration(_tracks);
    final metaLine = [
      if (_tracks.isNotEmpty) tracksWordShare(_tracks.length),
      if (durStr.isNotEmpty) durStr,
    ].join(' · ');

    final heroTint = Color.alphaBlend(
      cs.primary.withValues(alpha: glass ? 0.10 : 0.12),
      DesktopTokens.cardSurface(context, glass: glass),
    );

    return ListView(
      padding: const EdgeInsets.fromLTRB(22, 8, 22, 32),
      children: [
        Align(
          alignment: Alignment.centerLeft,
          child: FilledButton.tonalIcon(
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 36),
              padding: const EdgeInsets.symmetric(horizontal: 14),
              shape: const StadiumBorder(),
              backgroundColor: cs.onSurface.withValues(alpha: 0.08),
              foregroundColor: cs.onSurface,
            ),
            onPressed: () {
              tick();
              widget.nav.goBack();
            },
            icon: const Icon(Icons.arrow_back_rounded, size: 18),
            label: Text(
              tr('Назад'),
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
          ),
        ),
        const SizedBox(height: 14),
        Container(
          decoration: BoxDecoration(
            color: isFlowSurfacePreset()
                ? (Theme.of(context).brightness == Brightness.dark
                    ? const Color(0xFF000000)
                    : const Color(0xFFF4F3EE))
                : heroTint,
            borderRadius: BorderRadius.circular(isFlowSurfacePreset() ? 18 : 28),
            border: isFlowSurfacePreset()
                ? Border.all(
                    color: (Theme.of(context).brightness == Brightness.dark
                            ? Colors.white
                            : const Color(0xFF101012))
                        .withValues(alpha: 0.12),
                  )
                : DesktopTokens.panelBorder(context, glass: glass),
          ),
          clipBehavior: Clip.antiAlias,
          child: Stack(
            children: [
              if (isFlowSurfacePreset())
                const Positioned(
                  top: 0,
                  right: 0,
                  child: FlowHalftoneCornerAccent(cryo: true, width: 220, height: 140),
                )
              else
                const Positioned.fill(
                  child: IgnorePointer(
                    child: PolySilkWave(
                      showGlow: false,
                      intensity: 0.66,
                      amplitudeScale: 0.95,
                      verticalCenter: 0.74,
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.all(20),
                child: LayoutBuilder(
            builder: (context, c) {
              final compact = c.maxWidth < 580;
              final coverDim = compact ? 128.0 : 168.0;
              final artwork = DecoratedBox(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(compact ? 22 : 26),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.36),
                      blurRadius: 24,
                      offset: const Offset(0, 10),
                    ),
                  ],
                ),
                child: WaveCollectionArtwork(
                  collection: col,
                  tracks: _tracks,
                  size: coverDim,
                  borderRadius: compact ? 22 : 26,
                ),
              );

              final info = Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        col.kicker.toUpperCase(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 1.0,
                          color: cs.primary,
                        ),
                      ),
                      if (col.badge != null && col.badge!.isNotEmpty)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 2.5,
                          ),
                          decoration: BoxDecoration(
                            color: cs.primaryContainer.withValues(alpha: 0.55),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: cs.primary.withValues(alpha: 0.28),
                            ),
                          ),
                          child: Text(
                            col.badge!,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: cs.onPrimaryContainer,
                            ),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    col.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: t.textTheme.headlineLarge?.copyWith(
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.8,
                    ),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    col.subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  if (metaLine.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(
                      metaLine,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: cs.onSurfaceVariant.withValues(alpha: 0.85),
                      ),
                    ),
                  ],
                  const SizedBox(height: 16),
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Tooltip(
                        message:
                            _isCollectionPlaying ? tr('Пауза') : tr('Слушать'),
                        child: DesktopTapScale(
                          pressedScale: 0.94,
                          hoverScale: 1.04,
                          enabled: _tracks.isNotEmpty,
                          child: Material(
                            color: _tracks.isNotEmpty
                                ? cs.primary
                                : cs.surfaceContainerHighest,
                            shape: const CircleBorder(),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
                              customBorder: const CircleBorder(),
                              onTap:
                                  _tracks.isNotEmpty ? _toggleHeroPlay : null,
                              child: SizedBox.square(
                                dimension: 52,
                                child: Center(
                                  child: Icon(
                                    _isCollectionPlaying
                                        ? Icons.pause_rounded
                                        : Icons.play_arrow_rounded,
                                    size: 28,
                                    color: _tracks.isNotEmpty
                                        ? cs.onPrimary
                                        : cs.outline,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      Tooltip(
                        message: tr('Перемешать'),
                        child: IconButton(
                          style: IconButton.styleFrom(
                            fixedSize: const Size.square(44),
                            minimumSize: const Size.square(44),
                            padding: EdgeInsets.zero,
                            backgroundColor:
                                cs.onSurface.withValues(alpha: 0.08),
                            hoverColor: cs.onSurface.withValues(alpha: 0.15),
                            foregroundColor: cs.onSurface,
                          ),
                          onPressed: _tracks.isEmpty
                              ? null
                              : () => _playAt(0, shuffle: true),
                          icon: const Icon(Icons.shuffle_rounded, size: 22),
                        ),
                      ),
                      FilledButton.tonalIcon(
                        style: FilledButton.styleFrom(
                          minimumSize: const Size(0, 42),
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          shape: const StadiumBorder(),
                          backgroundColor: _savedPlaylistId != null
                              ? cs.primaryContainer
                              : null,
                          foregroundColor: _savedPlaylistId != null
                              ? cs.onPrimaryContainer
                              : null,
                        ),
                        onPressed:
                            (_tracks.isEmpty || _saving) ? null : _saveAsPlaylist,
                        icon: _saving
                            ? const SizedBox.square(
                                dimension: 16,
                                child:
                                    PolyLiquidLoader(strokeWidth: 2),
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
                                  : tr('Сохранить как плейлист')),
                        ),
                      ),
                      Tooltip(
                        message: tr('Обновить подборку'),
                        child: IconButton(
                          style: IconButton.styleFrom(
                            fixedSize: const Size.square(44),
                            minimumSize: const Size.square(44),
                            padding: EdgeInsets.zero,
                            backgroundColor:
                                cs.onSurface.withValues(alpha: 0.08),
                            hoverColor: cs.onSurface.withValues(alpha: 0.15),
                            foregroundColor: cs.onSurface,
                          ),
                          onPressed: _loading
                              ? null
                              : () {
                                  tick();
                                  unawaited(_loadTracks(refresh: true));
                                },
                          icon: _loading
                              ? SizedBox.square(
                                  dimension: 18,
                                  child: PolyLiquidLoader(
                                    strokeWidth: 2,
                                    color: cs.primary,
                                  ),
                                )
                              : const Icon(Icons.refresh_rounded, size: 20),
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
                    artwork,
                    const SizedBox(height: 16),
                    info,
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  artwork,
                  const SizedBox(width: 24),
                  Expanded(child: info),
                ],
              );
            },
          ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        if (_loading && _tracks.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 56),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const PolyLiquidLoader(),
                  const SizedBox(height: 12),
                  Text(
                    tr('Подбираем треки…'),
                    style: TextStyle(color: cs.onSurfaceVariant),
                  ),
                ],
              ),
            ),
          )
        else if (_tracks.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 52),
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(col.icon, size: 44, color: cs.outline),
                  const SizedBox(height: 12),
                  Text(
                    tr('В подборке пока нет треков'),
                    style: TextStyle(color: cs.onSurfaceVariant),
                  ),
                  const SizedBox(height: 14),
                  FilledButton.tonalIcon(
                    onPressed: () => _loadTracks(refresh: true),
                    icon: const Icon(Icons.refresh_rounded, size: 18),
                    label: Text(tr('Повторить')),
                  ),
                ],
              ),
            ),
          )
        else ...[
          _CollectionTableHeader(cs: cs),
          const SizedBox(height: 2),
          for (var i = 0; i < _tracks.length; i++)
            _maybeCascade(
              i,
              _CollectionTrackRow(
                displayNumber: i + 1,
                track: _tracks[i],
                isCurrent: _isTrackCurrent(_tracks[i]),
                isPlaying: _isTrackPlaying(_tracks[i]),
                isLiked: _isTrackLiked(_tracks[i]),
                onPlay: () => _playAt(i),
                onPlayPause: () => _toggleTrackPlay(i),
                onToggleLike: () => _toggleLike(_tracks[i]),
                onArtistTap: _tracks[i].artist.trim().isEmpty
                    ? null
                    : () {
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

Widget _maybeCascade(int idx, Widget row) =>
    idx < 12 ? DesktopCascadeItem(index: 2 + idx, child: row) : row;

class _CollectionTableHeader extends StatelessWidget {
  const _CollectionTableHeader({required this.cs});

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

class _CollectionTrackRow extends StatefulWidget {
  const _CollectionTrackRow({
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

  @override
  State<_CollectionTrackRow> createState() => _CollectionTrackRowState();
}

class _CollectionTrackRowState extends State<_CollectionTrackRow> {
  bool _hovered = false;
  bool _artistHovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = widget.track;
    final durStr = _fmtSec(t.durationSec);
    final hasArtist = t.artist.trim().isNotEmpty;
    final canArt = _canLoadArtUrl(t.artwork);

    final rowBg = widget.isCurrent
        ? cs.primaryContainer.withValues(alpha: 0.55)
        : (_hovered ? cs.onSurface.withValues(alpha: 0.06) : Colors.transparent);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onSecondaryTapDown: (_) => widget.onMenu(),
        child: Material(
          color: rowBg,
          borderRadius: BorderRadius.circular(14),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: widget.onPlay,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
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
                  ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: SizedBox.square(
                      dimension: 42,
                      child: canArt
                          ? artImage(t.artwork!, size: 42)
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
                        else
                          Text(
                            hasArtist ? t.artist : tr('Неизвестный'),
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
                        color: cs.onSurfaceVariant,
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
                          size: 18,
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
    );
  }
}
