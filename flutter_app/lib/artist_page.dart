// Профиль автора (SoundCloud / YouTube Music) and the track menu sheet.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'album_page.dart' show openCatalogAlbum;
import 'api.dart';
import 'art.dart';
import 'client_album_resolver.dart' show ArtistAlbumSummary, fetchArtistAlbums;
import 'confirm_dialog.dart';
import 'desktop/desktop_theme_tokens.dart' show DesktopNavScope;
import 'flow_surface.dart'
    show FlowPlasmaTarget, FlowSurfaceCanvas, FlowSurfaceMode;
import 'i18n.dart';
import 'music_folder.dart';
import 'offline_manager.dart';
import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import 'library_page.dart' show addToPlaylistSheet, inLibrary, deleteFromLibrary;
import 'main.dart' show audio, TrackGroup, friendlyError, MiniPlayer;
import 'player_extras.dart' show PillSwitch;
import 'search_extras.dart' show SearchSpotlightCard;
import 'search_source_preset.dart'
    show
        artistSearchOrderForSource,
        artistSourceDisplayLabel,
        loadArtistWithServerFallback,
        normalizeArtistSource;
import 'search_source_wheel.dart'
    show SearchSourceOption, SearchSourceWheelPicker;
import 'settings_page.dart' show tick;
import 'silk_wave.dart' show PolySilkWave;
import 'selection.dart';
import 'smart_wave.dart' show banWaveArtist, matchesArtistName, smartWave;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart';
import 'sync.dart' show syncVersion, toggleArtistFollowWithServer;
import 'theme.dart' show isFlowSurfacePreset;
import 'together.dart' show Together;
import 'track_source_switch.dart' show showTrackSourceSwitchSheet;

void openArtist(BuildContext context, Track t) {
  if (t.artist.trim().isEmpty) return;
  final nav = DesktopNavScope.peek(context);
  if (nav != null) {
    nav.openArtistView(t.artist, source: t.source);
    return;
  }
  Navigator.of(context).push(MaterialPageRoute(
    builder: (_) => ArtistPage(
      name: t.artist,
      source: normalizeArtistSource(t.source),
      seedSource: t.source,
      seedId: t.id,
    ),
  ));
}

/// The artist's own colours: a scheme seeded from their avatar (cached per URL).
final Map<String, Future<ColorScheme>> _schemes = {};
Future<ColorScheme>? artistScheme(String? avatar, Brightness b) {
  if (avatar == null) return null;
  return _schemes.putIfAbsent('$avatar|$b', () => ColorScheme.fromImageProvider(provider: artProvider(avatar, size: 64), brightness: b));
}

/// Wraps [child] in the artist's colour scheme once it is known.
/// Preserves pure monochrome Flow Surface (`#000000` / `#F4F3EE`) untouched.
class ArtistTheme extends StatelessWidget {
  const ArtistTheme({super.key, required this.avatar, required this.child});
  final String? avatar;
  final Widget child;
  @override
  Widget build(BuildContext context) {
    if (isFlowSurfacePreset()) return child;
    final base = Theme.of(context);
    final f = artistScheme(avatar, base.brightness);
    if (f == null) return child;
    return FutureBuilder<ColorScheme>(
      future: f,
      builder: (context, snap) => AnimatedTheme(
        data: snap.hasData ? base.copyWith(colorScheme: snap.data!.copyWith(surface: base.colorScheme.surface)) : base,
        child: child,
      ),
    );
  }
}

String compactCount(String raw) {
  final n = int.tryParse(raw);
  if (n == null) return raw;
  String f(double v) => v.toStringAsFixed(1).replaceAll('.0', '').replaceAll('.', ',');
  if (n >= 1000000) return '${f(n / 1e6)} ${tr('млн')}';
  if (n >= 1000) return '${f(n / 1e3)} ${tr('тыс.')}';
  return '$n';
}

class ArtistPage extends StatefulWidget {
  const ArtistPage({super.key, required this.name, required this.source, this.seedSource, this.seedId, this.preloaded});
  final String name;
  final String source;
  /// A track of this artist (its uploader account is the exact profile on SoundCloud).
  final String? seedSource;
  final String? seedId;
  /// Already fetched (from search) for [source].
  final Artist? preloaded;
  @override
  State<ArtistPage> createState() => _ArtistPageState();
}

class _ArtistPageState extends State<ArtistPage> {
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

  static String _normalizeFlowSource(String raw) => switch (raw) {
        'spotify' => 'spotify',
        'youtube' => 'youtube',
        _ => 'soundcloud',
      };

  late String source = normalizeArtistSource(widget.source);
  late Future<Artist> page = widget.preloaded != null ? Future.value(widget.preloaded!) : _load();
  late Future<bool> following = _isFollowing(source);
  List<ArtistAlbumSummary> _albums = const [];

  @override
  void initState() {
    super.initState();
    syncVersion.addListener(_onRemoteSync);
    unawaited(_loadAlbums(widget.name));
  }

  Future<void> _loadAlbums(String artistName) async {
    try {
      final list = await fetchArtistAlbums(artistName);
      if (mounted && list.isNotEmpty) {
        setState(() => _albums = list);
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    syncVersion.removeListener(_onRemoteSync);
    super.dispose();
  }

  void _onRemoteSync() {
    if (!mounted) return;
    setState(() => following = _isFollowing(source));
  }

  Future<bool> _isFollowing(String src) async {
    if (!Api.instance.signedIn) return false;
    final l = await followed();
    final target = widget.name.trim().toLowerCase();
    return l.any((a) => a.name.trim().toLowerCase() == target);
  }

  Future<void> _toggleFollow(String? avatar) async {
    if (!Api.instance.signedIn) return;
    final bool cur;
    try {
      cur = await _isFollowing(source);
    } catch (_) {
      return;
    }
    if (!mounted) return;
    setState(() {
      following = Future.value(!cur);
    });
    try {
      await toggleArtistFollowWithServer(
        source: source,
        name: widget.name,
        avatar: avatar,
        follow: !cur,
      );
    } catch (_) {
      if (mounted) {
        setState(() {
          following = _isFollowing(source);
        });
      }
    }
  }

  Future<Artist> _load() => loadArtistWithServerFallback(
        source: source,
        name: widget.name,
        seedId: source == widget.seedSource ? widget.seedId : null,
      );

  @override
  Widget build(BuildContext context) => FutureBuilder<Artist>(
        future: page,
        builder: (context, snap) => ArtistTheme(avatar: snap.data?.avatar, child: Builder(builder: (context) => _body(context, snap))),
      );

  Widget _body(BuildContext context, AsyncSnapshot<Artist> snap) {
    if (isFlowSurfacePreset()) {
      return _flowBody(context, snap);
    }
    final t = Theme.of(context);
    final s = t.colorScheme;
    final a = snap.data;
    return Scaffold(
      bottomNavigationBar: const SafeArea(top: false, child: Column(mainAxisSize: MainAxisSize.min, children: [MiniPlayer()])),
      // Transparent over the header; a solid bar once the list scrolls under it (the
      // back arrow used to sit on top of the tracks).
      appBar: AppBar(
        backgroundColor: WidgetStateColor.resolveWith((st) => st.contains(WidgetState.scrolledUnder) ? s.surfaceContainer : Colors.transparent),
        scrolledUnderElevation: 0,
      ),
      extendBodyBehindAppBar: true,
      body: WithSelection(
        allTracks: () => a?.tracks ?? const <Track>[],
        builder: (context, sel) => ColoredBox(
          color: s.surface,
          child: Builder(builder: (context) {
            final mq = MediaQuery.of(context);
            final w = mq.size.width;
            final h = mq.size.height;
            final avRadius = h < 500 ? 44.0 : (h < 640 || w < 340 ? 58.0 : 72.0);
            final hPad = w < 340 ? 12.0 : 16.0;
            final compactBtns = w < 380;
            final list = CustomScrollView(
              scrollCacheExtent: const ScrollCacheExtent.pixels(450.0),
              slivers: [
                SliverToBoxAdapter(
                  child: Stack(
                    children: [
                      const Positioned.fill(
                        child: IgnorePointer(
                          child: PolySilkWave(
                            showGlow: true,
                            showStrands: true,
                            intensity: 1.05,
                            amplitudeScale: 1.08,
                            verticalCenter: 0.56,
                            layerSpread: 0.14,
                          ),
                        ),
                      ),
                      Padding(
                        padding: EdgeInsets.fromLTRB(hPad, h < 500 ? 70 : 92, hPad, 14),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Center(
                              child: Container(
                                width: avRadius * 2,
                                height: avRadius * 2,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: s.primaryContainer,
                                  boxShadow: [
                                    BoxShadow(
                                      color: s.primary.withValues(alpha: 0.38),
                                      blurRadius: 28,
                                      spreadRadius: -2,
                                    ),
                                    BoxShadow(
                                      color: Colors.black.withValues(alpha: 0.38),
                                      blurRadius: 20,
                                      offset: const Offset(0, 8),
                                    ),
                                  ],
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: a?.avatar != null
                                    ? ClipOval(
                                        child: SizedBox.expand(
                                          child: artImage(a!.avatar!, size: avRadius * 2),
                                        ),
                                      )
                                    : Icon(Icons.person_rounded, size: avRadius * 0.85, color: s.onPrimaryContainer),
                              ),
                            ),
                            const SizedBox(height: 14),
                            Text(
                              a?.name ?? widget.name,
                              textAlign: TextAlign.center,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: t.textTheme.headlineMedium?.copyWith(
                                fontWeight: FontWeight.w800,
                                letterSpacing: -0.5,
                                color: s.onSurface,
                              ),
                            ),
                            if (a?.followers != null && a!.followers!.isNotEmpty) ...[
                              const SizedBox(height: 3),
                              Text(
                                '${tr('Исполнитель')} · ${compactCount(a.followers!)} ${tr('подписчиков')}',
                                textAlign: TextAlign.center,
                                style: TextStyle(fontSize: 13, color: s.onSurfaceVariant),
                              ),
                            ],
                            const SizedBox(height: 14),
                            if (Api.instance.signedIn)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 12),
                                child: FutureBuilder<bool>(
                                  future: following,
                                  builder: (context, snap) {
                                    final on = snap.data ?? false;
                                    final style = FilledButton.styleFrom(
                                      minimumSize: const Size(0, 36),
                                      padding: const EdgeInsets.symmetric(horizontal: 18),
                                      visualDensity: VisualDensity.compact,
                                      textStyle: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
                                    );
                                    final icon = Icon(on ? Icons.check_rounded : Icons.add_rounded, size: 18);
                                    final label = Text(on ? tr('Вы подписаны') : tr('Подписаться'), maxLines: 1, overflow: TextOverflow.ellipsis);
                                    return Center(
                                      child: on
                                          ? OutlinedButton.icon(style: OutlinedButton.styleFrom(minimumSize: const Size(0, 36), padding: const EdgeInsets.symmetric(horizontal: 18), visualDensity: VisualDensity.compact, foregroundColor: s.onSurfaceVariant, side: BorderSide(color: s.outlineVariant)), onPressed: () => _toggleFollow(a?.avatar), icon: icon, label: label)
                                          : FilledButton.tonalIcon(style: style, onPressed: () => _toggleFollow(a?.avatar), icon: icon, label: label),
                                    );
                                  },
                                ),
                              ),
                            PillSwitch(
                              items: const [(null, 'Spotify'), (null, 'SoundCloud'), (null, 'YouTube')],
                              dense: true,
                              selected: source == 'spotify' ? 0 : (source == 'youtube' ? 2 : 1),
                              onChanged: (i) {
                                sel.clear();
                                setState(() {
                                  source = i == 0 ? 'spotify' : (i == 2 ? 'youtube' : 'soundcloud');
                                  page = _load();
                                  following = _isFollowing(source);
                                });
                              },
                            ),
                            const SizedBox(height: 14),
                            if (a != null && a.tracks.isNotEmpty)
                              Row(children: [
                                Expanded(
                                  child: FilledButton.icon(
                                    style: FilledButton.styleFrom(
                                      minimumSize: Size.fromHeight(compactBtns ? 46 : 50),
                                      padding: EdgeInsets.symmetric(horizontal: compactBtns ? 10 : 18),
                                    ),
                                    onPressed: () => audio.playList(a.tracks, 0, shuffle: false),
                                    icon: const Icon(Icons.play_arrow_rounded),
                                    label: Text(tr('Слушать'), maxLines: 1, overflow: TextOverflow.ellipsis),
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: FilledButton.tonalIcon(
                                    style: FilledButton.styleFrom(
                                      minimumSize: Size.fromHeight(compactBtns ? 46 : 50),
                                      padding: EdgeInsets.symmetric(horizontal: compactBtns ? 10 : 18),
                                    ),
                                    onPressed: () => audio.playList(a.tracks, 0, shuffle: true),
                                    icon: const Icon(Icons.shuffle_rounded),
                                    label: Text(tr('Перемешать'), maxLines: 1, overflow: TextOverflow.ellipsis),
                                  ),
                                ),
                              ]),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                if (_albums.isNotEmpty)
                  SliverToBoxAdapter(
                    child: Padding(
                      padding: EdgeInsets.fromLTRB(hPad, 6, hPad, 16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            tr('Альбомы'),
                            style: t.textTheme.titleMedium?.copyWith(
                              fontWeight: FontWeight.w800,
                              color: s.onSurface,
                            ),
                          ),
                          const SizedBox(height: 10),
                          SizedBox(
                            height: 186,
                            child: ListView.separated(
                              scrollDirection: Axis.horizontal,
                              itemCount: _albums.length,
                              separatorBuilder: (_, _) =>
                                  const SizedBox(width: 12),
                              itemBuilder: (context, idx) {
                                final alb = _albums[idx];
                                final kindLabel = switch (alb.kind) {
                                  'ep' => tr('EP'),
                                  'single' => tr('Сингл'),
                                  _ => tr('Альбом'),
                                };
                                final sub = [
                                  if (alb.year != null && alb.year! > 0)
                                    '${alb.year}',
                                  kindLabel,
                                ].join(' · ');
                                final canArt = alb.artwork != null &&
                                    alb.artwork!.isNotEmpty &&
                                    !WidgetsBinding.instance.runtimeType
                                        .toString()
                                        .contains('Test');
                                return InkWell(
                                  borderRadius: BorderRadius.circular(14),
                                  onTap: () => openCatalogAlbum(context, alb),
                                  child: SizedBox(
                                    width: 132,
                                    child: Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.start,
                                      children: [
                                        ClipRRect(
                                          borderRadius:
                                              BorderRadius.circular(14),
                                          child: SizedBox.square(
                                            dimension: 132,
                                            child: canArt
                                                ? artImage(
                                                    alb.artwork!,
                                                    size: 132,
                                                  )
                                                : DecoratedBox(
                                                    decoration: BoxDecoration(
                                                      gradient: LinearGradient(
                                                        begin:
                                                            Alignment.topLeft,
                                                        end: Alignment
                                                            .bottomRight,
                                                        colors: [
                                                          s.primaryContainer,
                                                          s.tertiaryContainer,
                                                        ],
                                                      ),
                                                    ),
                                                    child: Center(
                                                      child: Icon(
                                                        Icons.album_rounded,
                                                        size: 38,
                                                        color:
                                                            s.onPrimaryContainer,
                                                      ),
                                                    ),
                                                  ),
                                          ),
                                        ),
                                        const SizedBox(height: 6),
                                        Text(
                                          alb.title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w700,
                                            color: s.onSurface,
                                          ),
                                        ),
                                        const SizedBox(height: 1),
                                        Text(
                                          sub,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 11.5,
                                            color: s.onSurfaceVariant,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                );
                              },
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(hPad, 0, hPad, sel.active ? 96 : 32),
                  sliver: snap.connectionState != ConnectionState.done
                      ? const SliverToBoxAdapter(
                          child: Padding(padding: EdgeInsets.all(32), child: Center(child: PolyLiquidLoader())),
                        )
                      : snap.hasError
                          ? SliverToBoxAdapter(
                              child: Padding(
                                padding: const EdgeInsets.all(24),
                                child: Text(
                                  '${snap.error}'.toLowerCase().contains('not found') || '${snap.error}'.contains('NotFound') ? tr('Здесь такого автора нет — попробуй другой источник') : tr('Не удалось загрузить профиль'),
                                  textAlign: TextAlign.center,
                                  style: TextStyle(color: s.onSurfaceVariant),
                                ),
                              ),
                            )
                          : TrackGroup(tracks: a!.tracks, selection: sel, sliver: true),
                ),
              ],
            );
            if (w >= 680) {
              return Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 680), child: list),
              );
            }
            return list;
          }),
        ),
      ),
    );
  }

  Widget _flowBody(BuildContext context, AsyncSnapshot<Artist> snap) {
    final t = Theme.of(context);
    final isDark = t.brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
    final inkMuted = ink.withValues(alpha: isDark ? 0.54 : 0.56);
    final inkDim = ink.withValues(alpha: isDark ? 0.38 : 0.42);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.09);
    final pillBg = ink.withValues(alpha: isDark ? 0.055 : 0.045);
    final pillBgActive = ink.withValues(alpha: isDark ? 0.14 : 0.10);
    final pillBorder = ink.withValues(alpha: 0.115);
    final pillBorderActive = ink.withValues(alpha: 0.24);
    final primaryBg = isDark ? Colors.white : const Color(0xFF101012);
    final primaryFg = isDark ? Colors.black : const Color(0xFFF4F3EE);

    final a = snap.data;
    final displayName =
        (a?.name.trim().isNotEmpty == true) ? a!.name : widget.name;
    final tracks = a?.tracks ?? const <Track>[];
    final normalizedSrc = _normalizeFlowSource(source);
    final canArtAv = a?.avatar != null &&
        a!.avatar!.isNotEmpty &&
        !WidgetsBinding.instance.runtimeType.toString().contains('Test');

    return Scaffold(
      backgroundColor: bg,
      bottomNavigationBar: const SafeArea(
        top: false,
        child: Column(mainAxisSize: MainAxisSize.min, children: [MiniPlayer()]),
      ),
      body: WithSelection(
        allTracks: () => tracks,
        builder: (context, sel) => ColoredBox(
          color: bg,
          child: Builder(
            builder: (context) {
              final mq = MediaQuery.of(context);
              final w = mq.size.width;
              final h = mq.size.height;
              final hPad = w < 340 ? 14.0 : 18.0;
              final avDim = h < 520 ? 64.0 : (w < 340 ? 74.0 : 86.0);
              final cardDim = w < 340 ? 108.0 : 122.0;
              final shelfHeight =
                  cardDim + 12.0 + mq.textScaler.scale(42.0);
              final topInset = mq.padding.top;

              final list = CustomScrollView(
                scrollCacheExtent: const ScrollCacheExtent.pixels(450.0),
                slivers: [
                  SliverToBoxAdapter(
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Positioned(
                          top: topInset,
                          left: 0,
                          right: 0,
                          height: 240,
                          child: IgnorePointer(
                            child: FlowSurfaceCanvas(
                              mode: FlowSurfaceMode.halftoneWave,
                              isLight: !isDark,
                              plasmaTarget: FlowPlasmaTarget.profile,
                            ),
                          ),
                        ),
                        Padding(
                          padding: EdgeInsets.fromLTRB(
                            hPad,
                            topInset + 10,
                            hPad,
                            18,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                children: [
                                  Material(
                                    color: pillBg,
                                    shape: StadiumBorder(
                                      side: BorderSide(
                                        color: pillBorder,
                                        width: 1,
                                      ),
                                    ),
                                    clipBehavior: Clip.antiAlias,
                                    child: InkWell(
                                      onTap: () {
                                        tick();
                                        Navigator.of(context).maybePop();
                                      },
                                      child: SizedBox(
                                        height: 34,
                                        child: Padding(
                                          padding: const EdgeInsets.only(
                                            left: 10,
                                            right: 13,
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(
                                                Icons.arrow_back_rounded,
                                                size: 16,
                                                color: ink.withValues(
                                                  alpha: 0.88,
                                                ),
                                              ),
                                              const SizedBox(width: 6),
                                              Text(
                                                tr('Назад'),
                                                style: TextStyle(
                                                  fontSize: 12.5,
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
                                  const Spacer(),
                                  SearchSourceWheelPicker(
                                    selectedId: normalizedSrc,
                                    compact: true,
                                    options: _artistSourceOptions,
                                    onSelected: (next) {
                                      if (source == next) return;
                                      tick();
                                      sel.clear();
                                      setState(() {
                                        source = next;
                                        page = _load();
                                        following = _isFollowing(source);
                                      });
                                    },
                                  ),
                                ],
                              ),
                              const SizedBox(height: 18),
                              Container(
                                width: avDim,
                                height: avDim,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: isDark
                                      ? const Color(0xFF151518)
                                      : const Color(0xFFE7E6E0),
                                  border: Border.all(
                                    color: ink.withValues(
                                      alpha: isDark ? 0.14 : 0.11,
                                    ),
                                    width: 1,
                                  ),
                                ),
                                clipBehavior: Clip.antiAlias,
                                child: canArtAv
                                    ? ClipOval(
                                        child: SizedBox.expand(
                                          child: artImage(
                                            a.avatar!,
                                            size: avDim,
                                          ),
                                        ),
                                      )
                                    : Center(
                                        child: Text(
                                          displayName.isNotEmpty
                                              ? displayName.characters.first
                                                  .toUpperCase()
                                              : '?',
                                          style: TextStyle(
                                            fontSize: avDim * 0.36,
                                            fontWeight: FontWeight.w800,
                                            color: ink.withValues(alpha: 0.86),
                                          ),
                                        ),
                                      ),
                              ),
                              const SizedBox(height: 14),
                              Text(
                                tr('Исполнитель').toUpperCase(),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: 1.35,
                                  color: inkDim,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                displayName,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: w < 340 ? 24 : 28,
                                  fontWeight: FontWeight.w800,
                                  letterSpacing: -0.8,
                                  height: 1.1,
                                  color: ink,
                                ),
                              ),
                              if (a?.followers != null &&
                                  a!.followers!.isNotEmpty) ...[
                                const SizedBox(height: 4),
                                Text(
                                  '${compactCount(a.followers!)} ${tr('подписчиков')}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13.2,
                                    color: inkMuted,
                                  ),
                                ),
                              ],
                              const SizedBox(height: 14),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Material(
                                    color: tracks.isNotEmpty
                                        ? primaryBg
                                        : ink.withValues(alpha: 0.08),
                                    shape: const StadiumBorder(),
                                    clipBehavior: Clip.antiAlias,
                                    child: InkWell(
                                      onTap: tracks.isEmpty
                                          ? null
                                          : () {
                                              tick();
                                              audio.playList(
                                                tracks,
                                                0,
                                                shuffle: false,
                                              );
                                            },
                                      child: SizedBox(
                                        height: 38,
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 17,
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(
                                                Icons.play_arrow_rounded,
                                                size: 18.5,
                                                color: tracks.isNotEmpty
                                                    ? primaryFg
                                                    : inkDim,
                                              ),
                                              const SizedBox(width: 6),
                                              Text(
                                                tr('Слушать'),
                                                style: TextStyle(
                                                  fontSize: 13.2,
                                                  fontWeight: FontWeight.w600,
                                                  color: tracks.isNotEmpty
                                                      ? primaryFg
                                                      : inkDim,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                  Material(
                                    color: pillBg,
                                    shape: CircleBorder(
                                      side: BorderSide(
                                        color: pillBorder,
                                        width: 1,
                                      ),
                                    ),
                                    clipBehavior: Clip.antiAlias,
                                    child: InkWell(
                                      customBorder: const CircleBorder(),
                                      onTap: tracks.isEmpty
                                          ? null
                                          : () {
                                              tick();
                                              audio.playList(
                                                tracks,
                                                0,
                                                shuffle: true,
                                              );
                                            },
                                      child: SizedBox.square(
                                        dimension: 38,
                                        child: Center(
                                          child: Icon(
                                            Icons.shuffle_rounded,
                                            size: 18,
                                            color: tracks.isNotEmpty
                                                ? ink.withValues(alpha: 0.88)
                                                : inkDim,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ),
                                  if (Api.instance.signedIn)
                                    FutureBuilder<bool>(
                                      future: following,
                                      builder: (context, fSnap) {
                                        final on = fSnap.data ?? false;
                                        return Material(
                                          color: on ? pillBgActive : pillBg,
                                          shape: StadiumBorder(
                                            side: BorderSide(
                                              color: on
                                                  ? pillBorderActive
                                                  : pillBorder,
                                              width: 1,
                                            ),
                                          ),
                                          clipBehavior: Clip.antiAlias,
                                          child: InkWell(
                                            onTap: () {
                                              tick();
                                              _toggleFollow(a?.avatar);
                                            },
                                            child: SizedBox(
                                              height: 38,
                                              child: Padding(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                  horizontal: 14,
                                                ),
                                                child: Row(
                                                  mainAxisSize:
                                                      MainAxisSize.min,
                                                  children: [
                                                    Icon(
                                                      on
                                                          ? Icons.check_rounded
                                                          : Icons.add_rounded,
                                                      size: 16.5,
                                                      color: ink.withValues(
                                                        alpha: 0.90,
                                                      ),
                                                    ),
                                                    const SizedBox(width: 6),
                                                    Text(
                                                      on
                                                          ? tr('Вы подписаны')
                                                          : tr('Подписаться'),
                                                      style: TextStyle(
                                                        fontSize: 13,
                                                        fontWeight: on
                                                            ? FontWeight.w600
                                                            : FontWeight.w500,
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
                                        );
                                      },
                                    ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                  if (_albums.isNotEmpty)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(hPad, 4, hPad, 18),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Text(
                                  tr('Альбомы'),
                                  style: TextStyle(
                                    fontSize: 17,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: -0.3,
                                    color: ink,
                                  ),
                                ),
                                const SizedBox(width: 8),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                    vertical: 2,
                                  ),
                                  decoration: BoxDecoration(
                                    color: ink.withValues(alpha: 0.08),
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    '${_albums.length}',
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      fontWeight: FontWeight.w700,
                                      color: inkMuted,
                                      fontFeatures: const [
                                        FontFeature.tabularFigures(),
                                      ],
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 10),
                            SizedBox(
                              height: shelfHeight,
                              child: ListView.separated(
                                scrollDirection: Axis.horizontal,
                                itemCount: _albums.length,
                                separatorBuilder: (_, _) =>
                                    const SizedBox(width: 12),
                                itemBuilder: (context, idx) {
                                  final alb = _albums[idx];
                                  final kindLabel = switch (alb.kind) {
                                    'ep' => tr('EP'),
                                    'single' => tr('Сингл'),
                                    _ => tr('Альбом'),
                                  };
                                  final sub = [
                                    if (alb.year != null && alb.year! > 0)
                                      '${alb.year}',
                                    kindLabel,
                                  ].join(' · ');
                                  final canArt = alb.artwork != null &&
                                      alb.artwork!.isNotEmpty &&
                                      !WidgetsBinding.instance.runtimeType
                                          .toString()
                                          .contains('Test');
                                  return GestureDetector(
                                    behavior: HitTestBehavior.opaque,
                                    onTap: () {
                                      tick();
                                      openCatalogAlbum(context, alb);
                                    },
                                    child: SizedBox(
                                      width: cardDim,
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          Container(
                                            width: cardDim,
                                            height: cardDim,
                                            decoration: BoxDecoration(
                                              borderRadius:
                                                  BorderRadius.circular(10),
                                              border: Border.all(
                                                color: hairline,
                                                width: 1,
                                              ),
                                              color: isDark
                                                  ? const Color(0xFF141417)
                                                  : const Color(0xFFE6E5DF),
                                            ),
                                            clipBehavior: Clip.antiAlias,
                                            child: canArt
                                                ? artImage(
                                                    alb.artwork!,
                                                    size: cardDim,
                                                  )
                                                : Center(
                                                    child: Icon(
                                                      Icons.album_rounded,
                                                      size: 36,
                                                      color: ink.withValues(
                                                        alpha: 0.34,
                                                      ),
                                                    ),
                                                  ),
                                          ),
                                          const SizedBox(height: 6),
                                          Text(
                                            alb.title,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 13,
                                              fontWeight: FontWeight.w700,
                                              color: ink,
                                            ),
                                          ),
                                          const SizedBox(height: 1),
                                          Text(
                                            sub,
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            style: TextStyle(
                                              fontSize: 11.5,
                                              color: inkMuted,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                  );
                                },
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (tracks.isNotEmpty)
                    SliverToBoxAdapter(
                      child: Padding(
                        padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 8),
                        child: Container(
                          padding: const EdgeInsets.only(bottom: 8),
                          decoration: BoxDecoration(
                            border: Border(
                              bottom: BorderSide(color: hairline, width: 1),
                            ),
                          ),
                          child: Text(
                            tr('Популярные треки'),
                            style: TextStyle(
                              fontSize: 17,
                              fontWeight: FontWeight.w800,
                              letterSpacing: -0.3,
                              color: ink,
                            ),
                          ),
                        ),
                      ),
                    ),
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(
                      hPad,
                      0,
                      hPad,
                      sel.active ? 96 : 32,
                    ),
                    sliver: snap.connectionState != ConnectionState.done
                        ? const SliverToBoxAdapter(
                            child: Padding(
                              padding: EdgeInsets.all(32),
                              child: Center(child: PolyLiquidLoader()),
                            ),
                          )
                        : snap.hasError
                            ? SliverToBoxAdapter(
                                child: Padding(
                                  padding: const EdgeInsets.all(24),
                                  child: Text(
                                    '${snap.error}'
                                                .toLowerCase()
                                                .contains('not found') ||
                                            '${snap.error}'.contains('NotFound')
                                        ? tr('Здесь такого автора нет — попробуй другой источник')
                                        : tr('Не удалось загрузить профиль'),
                                    textAlign: TextAlign.center,
                                    style: TextStyle(color: inkMuted),
                                  ),
                                ),
                              )
                            : TrackGroup(
                                tracks: tracks,
                                selection: sel,
                                sliver: true,
                              ),
                  ),
                ],
              );

              if (w >= 680) {
                return Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 680),
                    child: list,
                  ),
                );
              }
              return list;
            },
          ),
        ),
      ),
    );
  }
}

/// Top search hit when the query is an artist's exact name: borderless ambient
/// spotlight with circular avatar on the left; tap → the full profile.
class ArtistHit extends StatelessWidget {
  const ArtistHit({
    super.key,
    required this.artist,
    required this.source,
    this.onTapOverride,
    this.onPlayOverride,
  });
  final Artist artist;
  final String source;
  final VoidCallback? onTapOverride;
  final VoidCallback? onPlayOverride;

  @override
  Widget build(BuildContext context) {
    final subtitle = [
      tr('Исполнитель'),
      artistSourceDisplayLabel(source),
      if (artist.followers != null && artist.followers!.isNotEmpty)
        '${compactCount(artist.followers!)} ${tr('подписчиков')}',
    ].join(' · ');

    return SearchSpotlightCard(
      title: artist.name,
      subtitle: subtitle,
      artworkUrl: artist.avatar,
      circularArtwork: true,
      fallbackIcon: Icons.person_rounded,
      playTooltip: tr('Слушать'),
      onTap: onTapOverride ??
          () => Navigator.of(context).push(
            MaterialPageRoute(
              builder: (_) => ArtistPage(
                name: artist.name,
                source: source,
                preloaded: artist,
              ),
            ),
          ),
      onPlayTap: artist.tracks.isEmpty
          ? null
          : (onPlayOverride ?? () => audio.playList(artist.tracks, 0)),
    );
  }
}

/// The artist whose name is exactly [query] (normalised), for the search hit card.
/// "all" tries YouTube Music first (richer profiles), then SoundCloud.
Future<(Artist, String)?> findArtist(String query, String source) async {
  final order = artistSearchOrderForSource(source);
  for (final src in order) {
    try {
      final a = await loadArtistWithServerFallback(
        source: src,
        name: query,
        seedId: null,
      );
      if (a.tracks.isNotEmpty) return (a, src);
    } catch (_) {}
  }
  return null;
}

/// The track's own page on its service (YouTube Music / SoundCloud / Bandcamp / Spotify).
String? sourceLink(Track t) {
  if (t.source == 'youtube') return 'https://music.youtube.com/watch?v=${Uri.encodeQueryComponent(t.id)}';
  if (t.source == 'spotify') return 'https://open.spotify.com/track/${Uri.encodeQueryComponent(t.id)}';
  if (t.id.startsWith('https://')) return t.id; // SoundCloud / Bandcamp ids are their page URLs
  return null;
}

/// Share link: opens Poly Music on this track (Android App Link); without the app
/// the page offers to install it or listen on the original service.
/// `https://music.polyhrome.online/t/<source>/<base64url id>?t=<title>&a=<artist>&i=<art>`
String? trackLink(Track t) {
  if (sourceLink(t) == null) return null; // files imported from the phone
  final id = base64Url.encode(utf8.encode(t.id)).replaceAll('=', '');
  return Uri.https('music.polyhrome.online', '/t/${t.source}/$id', {
    't': t.title,
    if (t.artist.isNotEmpty) 'a': t.artist,
    if (t.artwork != null) 'i': t.artwork!,
  }).toString();
}

/// The short link from the server (music.polyhrome.online/s/<code>); the long one
/// when the server can't be reached.
Future<String?> shareLink(Track t) async {
  final long = trackLink(t);
  if (long == null) return null;
  try {
    return await Api.instance.shortLink(t.source, t.id, t.title, t.artist, t.artwork);
  } catch (_) {
    return long;
  }
}

/// System share sheet (Telegram etc.) with "Artist — Title" and the link.
Future<void> shareTrack(Track t) async {
  final link = await shareLink(t);
  if (link == null) return;
  final name = [t.artist, t.title].where((s) => s.trim().isNotEmpty).join(' — ');
  await SharePlus.instance.share(ShareParams(text: '$name\n$link'));
}

/// ⋮ on a track: play, like, artist, similar; [onRemove] adds «remove from this list».
/// Bumped when a download starts, finishes or is removed: buttons re-check.
final downloadsVersion = ValueNotifier<int>(0);
final _downloading = <String>{};
bool isDownloading(Track t) => _downloading.contains('${t.source}:${t.id}');

/// Downloads [t] for offline play, with snackbars; a second tap while it runs is ignored.
Future<void> downloadTrack(BuildContext context, Track t) async {
  final key = '${t.source}:${t.id}';
  if (!_downloading.add(key)) return;
  downloadsVersion.value++;
  final m = ScaffoldMessenger.of(context);
  m.showSnackBar(SnackBar(content: Text(tr('Скачиваю «{t}»…').replaceAll('{t}', t.title))));
  try {
    await download(source: t.source, id: t.id);
    await rememberDownload(track: t);
    unawaited(saveOfflineIndexEntry(t));
    unawaited(mirrorTrackToMusicFolder(t));
    m.showSnackBar(SnackBar(content: Text(tr('Скачано в папку Music — играет и без интернета'))));
  } catch (e) {
    m.showSnackBar(SnackBar(content: Text(tr('Не удалось скачать: {e}').replaceAll('{e}', friendlyError(e)))));
  } finally {
    _downloading.remove(key);
    downloadsVersion.value++;
  }
}

Future<void> removeTrackDownload(Track t) async {
  try {
    await removeDownload(source: t.source, id: t.id);
    await forgetDownload(source: t.source, id: t.id);
    unawaited(removeOfflineIndexEntry(t.source, t.id));
    unawaited(removeTrackFromMusicFolder(t));
  } catch (_) {}
  downloadsVersion.value++;
}

/// Stores the latest desktop pointer position in root-overlay coordinates so
/// `showTrackMenu(context, track)` opens right beside the clicked `•••` button
/// or right-click spot without changing any caller signature.
class DesktopTrackMenuAnchor {
  DesktopTrackMenuAnchor._();
  static Offset? lastPointer;
}

OverlayEntry? _activeTrackMenuOverlay;

void _dismissActiveTrackMenu() {
  _activeTrackMenuOverlay?.remove();
  _activeTrackMenuOverlay = null;
}

void showTrackMenu(
  BuildContext context,
  Track t, {
  VoidCallback? onRemove,
  String? removeLabel,
  List<(IconData, String, VoidCallback)> extra = const [],
  Offset? anchor,
}) {
  final isDesktop = DesktopNavScope.peek(context) != null ||
      MediaQuery.sizeOf(context).width >= 680;
  if (isDesktop) {
    _showDesktopTrackDropdown(
      context,
      t,
      onRemove: onRemove,
      removeLabel: removeLabel,
      extra: extra,
      anchor: anchor,
    );
    return;
  }

  final flowSheet = isFlowSurfacePreset();
  final isDarkSheet = Theme.of(context).brightness == Brightness.dark;
  final flowBg = isDarkSheet ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
  final flowInk = isDarkSheet ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
  final flowHairline = flowInk.withValues(alpha: isDarkSheet ? 0.085 : 0.09);
  const flowDanger = Color(0xFFE5484D);

  showModalBottomSheet(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    backgroundColor: flowSheet ? flowBg : null,
    elevation: flowSheet ? 0 : null,
    shape: flowSheet
        ? RoundedRectangleBorder(
            borderRadius: const BorderRadius.vertical(top: Radius.circular(22)),
            side: BorderSide(
              color: flowInk.withValues(alpha: isDarkSheet ? 0.11 : 0.12),
              width: 1,
            ),
          )
        : null,
    constraints: const BoxConstraints(maxWidth: 560),
    builder: (ctx) {
      final cs = Theme.of(ctx).colorScheme;
      final compact = MediaQuery.sizeOf(ctx).width < 360;
      final inRoom = Together.instance.active;
      return SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.82),
          child: ListTileTheme.merge(
            horizontalTitleGap: compact ? 12 : 16,
            contentPadding: EdgeInsets.symmetric(horizontal: compact ? 14 : 18),
            iconColor: flowSheet ? flowInk.withValues(alpha: 0.86) : null,
            textColor: flowSheet ? flowInk : null,
            child: ListView(shrinkWrap: true, padding: EdgeInsets.zero, children: [
              ListTile(
                leading: ClipRRect(
                  borderRadius: BorderRadius.circular(flowSheet ? 8 : 12),
                  child: SizedBox.square(
                    dimension: compact ? 46 : 52,
                    child: t.artwork == null
                        ? ColoredBox(
                            color: flowSheet
                                ? flowInk.withValues(alpha: 0.08)
                                : cs.surfaceContainerHigh,
                            child: Icon(
                              Icons.music_note_rounded,
                              color: flowSheet
                                  ? flowInk.withValues(alpha: 0.56)
                                  : cs.onSurfaceVariant,
                            ),
                          )
                        : artImage(t.artwork!),
                  ),
                ),
                title: Text(
                  t.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    color: flowSheet ? flowInk : null,
                  ),
                ),
                subtitle: Text(
                  t.artist,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: flowSheet
                      ? TextStyle(color: flowInk.withValues(alpha: 0.56))
                      : null,
                ),
                tileColor: Colors.transparent,
              ),
              Divider(
                height: 1,
                thickness: 1,
                color: flowSheet ? flowHairline : null,
              ),
              ListTile(
                tileColor: Colors.transparent,
                leading: const Icon(Icons.queue_play_next_rounded),
                title: Text(
                  inRoom ? tr('После следующего в комнате') : tr('Включить следующим'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                onTap: () async {
                  Navigator.pop(ctx);
                  final m = ScaffoldMessenger.of(context);
                  try {
                    if (inRoom) {
                      await audio.addToQueue([t], afterNextInRoom: true);
                      m.showSnackBar(SnackBar(
                        content: Text(
                          t.source == 'local'
                              ? tr('Файлы с телефона нельзя добавить в комнату')
                              : tr('После следующего в комнате: «{t}»').replaceAll('{t}', t.title),
                        ),
                      ));
                    } else {
                      await audio.playNext([t]);
                      m.showSnackBar(SnackBar(content: Text(tr('Включится следующим: «{t}»').replaceAll('{t}', t.title))));
                    }
                  } catch (_) {
                    m.showSnackBar(SnackBar(content: Text(tr('Не получилось'))));
                  }
                },
              ),
              ListTile(
                tileColor: Colors.transparent,
                leading: const Icon(Icons.add_to_queue_rounded),
                title: Text(tr('Добавить в очередь'), maxLines: 2, overflow: TextOverflow.ellipsis),
                onTap: () async {
                  Navigator.pop(ctx);
                  final m = ScaffoldMessenger.of(context);
                  try {
                    await audio.addToQueue([t]);
                    m.showSnackBar(SnackBar(
                      content: Text(
                        inRoom && t.source == 'local'
                            ? tr('Файлы с телефона нельзя добавить в комнату')
                            : tr('Добавлено в очередь: «{t}»').replaceAll('{t}', t.title),
                      ),
                    ));
                  } catch (_) {
                    m.showSnackBar(SnackBar(content: Text(tr('Не получилось'))));
                  }
                },
              ),
              for (final (icon, label, action) in extra)
                ListTile(tileColor: Colors.transparent, leading: Icon(icon), title: Text(label, maxLines: 2, overflow: TextOverflow.ellipsis), onTap: () {
                  Navigator.pop(ctx);
                  action();
                }),
              if (onRemove != null)
                ListTile(
                  tileColor: Colors.transparent,
                  leading: Icon(
                    Icons.remove_circle_outline_rounded,
                    color: flowSheet ? flowDanger : null,
                  ),
                  title: Text(
                    removeLabel ?? tr('Убрать из плейлиста'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: flowSheet ? const TextStyle(color: flowDanger) : null,
                  ),
                  onTap: () {
                    Navigator.pop(ctx);
                    onRemove();
                  },
                ),
              if (trackLink(t) != null) ...[
                ListTile(tileColor: Colors.transparent, leading: const Icon(Icons.share_rounded), title: Text(tr('Поделиться'), maxLines: 1, overflow: TextOverflow.ellipsis), onTap: () {
                  Navigator.pop(ctx);
                  shareTrack(t);
                }),
                ListTile(tileColor: Colors.transparent, leading: const Icon(Icons.link_rounded), title: Text(tr('Скопировать ссылку'), maxLines: 1, overflow: TextOverflow.ellipsis), onTap: () {
                  Navigator.pop(ctx);
                  final m = ScaffoldMessenger.of(context);
                  shareLink(t).then((link) {
                    if (link == null) return;
                    Clipboard.setData(ClipboardData(text: link));
                    m.showSnackBar(SnackBar(content: Text(tr('Ссылка скопирована'))));
                  });
                }),
              ],
              ListTile(tileColor: Colors.transparent, leading: const Icon(Icons.radio_rounded), title: Text(tr('Радио по треку'), maxLines: 1, overflow: TextOverflow.ellipsis), onTap: () async {
                Navigator.pop(ctx);
                Future<List<Track>> moreSeeded() async {
                  try {
                    final next = Api.instance.signedIn ? await smartWave(seed: t) : const <Track>[];
                    final base = next.isNotEmpty ? next : await related(source: t.source, id: t.id);
                    return base.where((x) => x.source != t.source || x.id != t.id).toList();
                  } catch (_) {
                    return const <Track>[];
                  }
                }
                var l = const <Track>[];
                try {
                  final w = Api.instance.signedIn ? await smartWave(seed: t) : const <Track>[];
                  l = w.isNotEmpty
                      ? w.where((x) => x.source != t.source || x.id != t.id).toList()
                      : await related(source: t.source, id: t.id);
                } catch (_) {}
                if (!context.mounted) return;
                try {
                  await audio.playList([t, ...l], 0, more: moreSeeded, wave: false);
                } catch (_) {}
              }),
              if (t.title.trim().isNotEmpty)
                ListTile(
                  tileColor: Colors.transparent,
                  leading: const Icon(Icons.swap_horiz_rounded),
                  title: Text(tr('Другой источник'), maxLines: 1, overflow: TextOverflow.ellipsis),
                  onTap: () {
                    Navigator.pop(ctx);
                    if (context.mounted) {
                      unawaited(showTrackSourceSwitchSheet(context, t));
                    }
                  },
                ),
              ListTile(tileColor: Colors.transparent, leading: Icon(Icons.repeat_one_rounded, color: audio.loopOn(t) ? cs.primary : null), title: Text(tr('Слушать по кругу'), maxLines: 1, overflow: TextOverflow.ellipsis), trailing: audio.loopOn(t) ? Icon(Icons.check_rounded, color: cs.primary) : null, onTap: () {
                Navigator.pop(ctx);
                audio.setLoopOne(t);
              }),
              if (t.source != 'local') // a file from the phone is already on it
                FutureBuilder<bool>(
                  future: isDownloaded(source: t.source, id: t.id),
                  builder: (_, snap) => snap.data == true
                      ? Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            ListTile(
                              tileColor: Colors.transparent,
                              leading: const Icon(Icons.refresh_rounded),
                              title: Text(tr('Перекачать'), maxLines: 1, overflow: TextOverflow.ellipsis),
                              onTap: () {
                                Navigator.pop(ctx);
                                unawaited(OfflineManager.instance.redownloadTrack(context, t));
                              },
                            ),
                            ListTile(
                              tileColor: Colors.transparent,
                              leading: const Icon(Icons.download_done_rounded),
                              title: Text(tr('Удалить загрузку'), maxLines: 1, overflow: TextOverflow.ellipsis),
                              onTap: () async {
                                Navigator.pop(ctx);
                                if (!context.mounted) return;
                                if (!await showPolyConfirmDialog(
                                  context,
                                  title: tr('Удалить загрузку?'),
                                  message: tr('Трек «{t}» останется в медиатеке, но без интернета играть не будет.').replaceAll('{t}', t.title),
                                )) {
                                  return;
                                }
                                await removeTrackDownload(t);
                              },
                            ),
                          ],
                        )
                      : ListTile(tileColor: Colors.transparent, leading: const Icon(Icons.download_rounded), title: Text(tr('Скачать'), maxLines: 1, overflow: TextOverflow.ellipsis), onTap: () {
                          Navigator.pop(ctx);
                          downloadTrack(context, t);
                        }),
                ),
              // From anywhere (player, search, wave): out of liked + every playlist at once.
              if (onRemove == null)
                FutureBuilder<bool>(
                  future: inLibrary(t),
                  builder: (_, snap) => snap.data != true
                      ? const SizedBox.shrink()
                      : ListTile(
                          tileColor: Colors.transparent,
                          leading: Icon(
                            Icons.delete_outline_rounded,
                            color: flowSheet ? flowDanger : null,
                          ),
                          title: Text(
                            tr('Удалить из медиатеки'),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: flowSheet
                                ? const TextStyle(color: flowDanger)
                                : null,
                          ),
                          onTap: () {
                            Navigator.pop(ctx);
                            deleteFromLibrary(context, t);
                          },
                        ),
                ),
              ListTile(tileColor: Colors.transparent, leading: const Icon(Icons.playlist_add_rounded), title: Text(tr('В плейлист…'), maxLines: 1, overflow: TextOverflow.ellipsis), onTap: () {
                Navigator.pop(ctx);
                addToPlaylistSheet(context, t);
              }),
              if (t.artist.trim().isNotEmpty) ...[
                if (flowSheet)
                  Divider(height: 1, thickness: 1, color: flowHairline),
                ListTile(tileColor: Colors.transparent, leading: const Icon(Icons.person_rounded), title: Text(tr('Профиль автора: {a}').replaceAll('{a}', t.artist), maxLines: 2, overflow: TextOverflow.ellipsis), onTap: () {
                  Navigator.pop(ctx);
                  openArtist(context, t);
                }),
                if (Api.instance.signedIn)
                  ListTile(
                    tileColor: Colors.transparent,
                    leading: Icon(
                      Icons.person_off_rounded,
                      color: flowSheet ? flowDanger : null,
                    ),
                    title: Text(
                      tr('Не предлагать исполнителя'),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: flowSheet
                          ? const TextStyle(color: flowDanger)
                          : null,
                    ),
                    onTap: () async {
                    Navigator.pop(ctx);
                    if (!context.mounted) return;
                    if (!await showPolyConfirmDialog(
                      context,
                      title: tr('Скрыть исполнителя?'),
                      message: tr('Треки «{a}» больше не будут попадаться в «Моей волне».').replaceAll('{a}', t.artist),
                    )) {
                      return;
                    }
                    await banWaveArtist(t.artist);
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text(tr('Исполнитель скрыт из волны: {a}').replaceAll('{a}', t.artist))),
                      );
                    }
                    final cur = audio.current;
                    if (audio.isWave && cur != null && matchesArtistName(cur.artist, t.artist)) {
                      audio.skipToNext();
                    }
                  }),
              ],
            ]),
          ),
        ),
      );
    },
  );
}

void _showDesktopTrackDropdown(
  BuildContext hostContext,
  Track t, {
  VoidCallback? onRemove,
  String? removeLabel,
  List<(IconData, String, VoidCallback)> extra = const [],
  Offset? anchor,
}) {
  _dismissActiveTrackMenu();
  final overlay = Overlay.maybeOf(hostContext, rootOverlay: true);
  if (overlay == null) return;
  final screen = MediaQuery.sizeOf(hostContext);
  final resolvedAnchor = anchor ??
      DesktopTrackMenuAnchor.lastPointer ??
      Offset(screen.width * 0.5, screen.height * 0.35);

  late final OverlayEntry entry;
  entry = OverlayEntry(
    builder: (_) => _PolyTrackMenuPopover(
      hostContext: hostContext,
      track: t,
      anchor: resolvedAnchor,
      onRemove: onRemove,
      removeLabel: removeLabel,
      extra: extra,
      onDismiss: () {
        if (_activeTrackMenuOverlay == entry) {
          _dismissActiveTrackMenu();
        } else {
          entry.remove();
        }
      },
    ),
  );
  _activeTrackMenuOverlay = entry;
  overlay.insert(entry);
}

class _TrackDropdownEntry {
  const _TrackDropdownEntry.item({
    required this.icon,
    required this.label,
    required this.onTap,
    this.checked = false,
    this.danger = false,
  }) : isDivider = false;

  const _TrackDropdownEntry.divider()
      : isDivider = true,
        icon = null,
        label = '',
        onTap = null,
        checked = false,
        danger = false;

  final bool isDivider;
  final IconData? icon;
  final String label;
  final VoidCallback? onTap;
  final bool checked;
  final bool danger;
}

/// Floating track menu matching `PolySettingsDropdown` (`#040405` / `#FFFFFF`,
/// `12px` radius, `1px` hairline border, `170ms` slide+scale animation).
class _PolyTrackMenuPopover extends StatefulWidget {
  const _PolyTrackMenuPopover({
    required this.hostContext,
    required this.track,
    required this.anchor,
    required this.onDismiss,
    this.onRemove,
    this.removeLabel,
    this.extra = const [],
  });

  final BuildContext hostContext;
  final Track track;
  final Offset anchor;
  final VoidCallback onDismiss;
  final VoidCallback? onRemove;
  final String? removeLabel;
  final List<(IconData, String, VoidCallback)> extra;

  @override
  State<_PolyTrackMenuPopover> createState() => _PolyTrackMenuPopoverState();
}

class _PolyTrackMenuPopoverState extends State<_PolyTrackMenuPopover>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;
  late final Animation<double> _anim;
  final FocusNode _focus = FocusNode();
  int _hoveredIdx = -1;
  bool? _downloaded;
  bool? _inLib;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 170),
    );
    _anim = CurvedAnimation(parent: _ctrl, curve: Curves.easeOutCubic);
    _ctrl.forward();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
    if (widget.track.source != 'local') {
      isDownloaded(source: widget.track.source, id: widget.track.id).then((v) {
        if (mounted) setState(() => _downloaded = v);
      }).catchError((_) {});
    }
    if (widget.onRemove == null) {
      inLibrary(widget.track).then((v) {
        if (mounted) setState(() => _inLib = v);
      }).catchError((_) {});
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    _focus.dispose();
    super.dispose();
  }

  List<_TrackDropdownEntry> _buildEntries() {
    final t = widget.track;
    final ctx = widget.hostContext;
    final inRoom = Together.instance.active;
    final out = <_TrackDropdownEntry>[
      _TrackDropdownEntry.item(
        icon: Icons.queue_play_next_rounded,
        label: inRoom
            ? tr('После следующего в комнате')
            : tr('Включить следующим'),
        onTap: () async {
          widget.onDismiss();
          if (!ctx.mounted) return;
          final m = ScaffoldMessenger.of(ctx);
          try {
            if (inRoom) {
              await audio.addToQueue([t], afterNextInRoom: true);
              m.showSnackBar(SnackBar(
                content: Text(
                  t.source == 'local'
                      ? tr('Файлы с телефона нельзя добавить в комнату')
                      : tr('После следующего в комнате: «{t}»')
                          .replaceAll('{t}', t.title),
                ),
              ));
            } else {
              await audio.playNext([t]);
              m.showSnackBar(SnackBar(
                content: Text(
                  tr('Включится следующим: «{t}»').replaceAll('{t}', t.title),
                ),
              ));
            }
          } catch (_) {
            m.showSnackBar(SnackBar(content: Text(tr('Не получилось'))));
          }
        },
      ),
      _TrackDropdownEntry.item(
        icon: Icons.add_to_queue_rounded,
        label: tr('Добавить в очередь'),
        onTap: () async {
          widget.onDismiss();
          if (!ctx.mounted) return;
          final m = ScaffoldMessenger.of(ctx);
          try {
            await audio.addToQueue([t]);
            m.showSnackBar(SnackBar(
              content: Text(
                inRoom && t.source == 'local'
                    ? tr('Файлы с телефона нельзя добавить в комнату')
                    : tr('Добавлено в очередь: «{t}»')
                        .replaceAll('{t}', t.title),
              ),
            ));
          } catch (_) {
            m.showSnackBar(SnackBar(content: Text(tr('Не получилось'))));
          }
        },
      ),
    ];

    for (final (icon, label, action) in widget.extra) {
      out.add(_TrackDropdownEntry.item(
        icon: icon,
        label: label,
        onTap: () {
          widget.onDismiss();
          action();
        },
      ));
    }

    if (widget.onRemove != null) {
      out.add(_TrackDropdownEntry.item(
        icon: Icons.remove_circle_outline_rounded,
        label: widget.removeLabel ?? tr('Убрать из плейлиста'),
        danger: true,
        onTap: () {
          widget.onDismiss();
          widget.onRemove!.call();
        },
      ));
    }

    if (trackLink(t) != null) {
      out.add(const _TrackDropdownEntry.divider());
      out.add(_TrackDropdownEntry.item(
        icon: Icons.share_outlined,
        label: tr('Поделиться'),
        onTap: () {
          widget.onDismiss();
          shareTrack(t);
        },
      ));
      out.add(_TrackDropdownEntry.item(
        icon: Icons.link_rounded,
        label: tr('Скопировать ссылку'),
        onTap: () {
          widget.onDismiss();
          if (!ctx.mounted) return;
          final m = ScaffoldMessenger.of(ctx);
          shareLink(t).then((link) {
            if (link == null) return;
            Clipboard.setData(ClipboardData(text: link));
            m.showSnackBar(SnackBar(content: Text(tr('Ссылка скопирована'))));
          });
        },
      ));
    }

    out.add(const _TrackDropdownEntry.divider());
    out.add(_TrackDropdownEntry.item(
      icon: Icons.sensors_rounded,
      label: tr('Радио по треку'),
      onTap: () async {
        widget.onDismiss();
        Future<List<Track>> moreSeeded() async {
          try {
            final next = Api.instance.signedIn
                ? await smartWave(seed: t)
                : const <Track>[];
            final base =
                next.isNotEmpty ? next : await related(source: t.source, id: t.id);
            return base.where((x) => x.source != t.source || x.id != t.id).toList();
          } catch (_) {
            return const <Track>[];
          }
        }
        var l = const <Track>[];
        try {
          final w = Api.instance.signedIn
              ? await smartWave(seed: t)
              : const <Track>[];
          l = w.isNotEmpty
              ? w.where((x) => x.source != t.source || x.id != t.id).toList()
              : await related(source: t.source, id: t.id);
        } catch (_) {}
        if (!ctx.mounted) return;
        try {
          await audio.playList([t, ...l], 0, more: moreSeeded, wave: false);
        } catch (_) {}
      },
    ));
    out.add(_TrackDropdownEntry.item(
      icon: Icons.repeat_one_rounded,
      label: tr('Слушать по кругу'),
      checked: audio.loopOn(t),
      onTap: () {
        widget.onDismiss();
        audio.setLoopOne(t);
      },
    ));
    if (t.title.trim().isNotEmpty) {
      out.add(_TrackDropdownEntry.item(
        icon: Icons.swap_horiz_rounded,
        label: tr('Другой источник'),
        onTap: () {
          widget.onDismiss();
          if (ctx.mounted) {
            unawaited(showTrackSourceSwitchSheet(ctx, t));
          }
        },
      ));
    }

    if (t.source != 'local') {
      if (_downloaded == true) {
        out.add(_TrackDropdownEntry.item(
          icon: Icons.refresh_rounded,
          label: tr('Перекачать'),
          onTap: () {
            widget.onDismiss();
            if (ctx.mounted) {
              unawaited(OfflineManager.instance.redownloadTrack(ctx, t));
            }
          },
        ));
        out.add(_TrackDropdownEntry.item(
          icon: Icons.download_done_rounded,
          label: tr('Удалить загрузку'),
          onTap: () async {
            widget.onDismiss();
            if (!ctx.mounted) return;
            if (!await showPolyConfirmDialog(
              ctx,
              title: tr('Удалить загрузку?'),
              message: tr('Трек «{t}» останется в медиатеке, но без интернета играть не будет.')
                  .replaceAll('{t}', t.title),
            )) {
              return;
            }
            await removeTrackDownload(t);
          },
        ));
      } else {
        out.add(_TrackDropdownEntry.item(
          icon: Icons.download_rounded,
          label: tr('Скачать'),
          onTap: () {
            widget.onDismiss();
            if (ctx.mounted) downloadTrack(ctx, t);
          },
        ));
      }
    }

    out.add(_TrackDropdownEntry.item(
      icon: Icons.playlist_add_rounded,
      label: tr('В плейлист…'),
      onTap: () {
        widget.onDismiss();
        if (ctx.mounted) addToPlaylistSheet(ctx, t);
      },
    ));

    if (widget.onRemove == null && _inLib == true) {
      out.add(_TrackDropdownEntry.item(
        icon: Icons.delete_outline_rounded,
        label: tr('Удалить из медиатеки'),
        danger: true,
        onTap: () {
          widget.onDismiss();
          if (ctx.mounted) deleteFromLibrary(ctx, t);
        },
      ));
    }

    if (t.artist.trim().isNotEmpty) {
      out.add(const _TrackDropdownEntry.divider());
      out.add(_TrackDropdownEntry.item(
        icon: Icons.person_outline_rounded,
        label: tr('Профиль автора: {a}').replaceAll('{a}', t.artist),
        onTap: () {
          widget.onDismiss();
          if (ctx.mounted) openArtist(ctx, t);
        },
      ));
      if (Api.instance.signedIn) {
        out.add(_TrackDropdownEntry.item(
          icon: Icons.block_rounded,
          label: tr('Не предлагать исполнителя'),
          danger: true,
          onTap: () async {
            widget.onDismiss();
            if (!ctx.mounted) return;
            if (!await showPolyConfirmDialog(
              ctx,
              title: tr('Скрыть исполнителя?'),
              message: tr('Треки «{a}» больше не будут попадаться в «Моей волне».')
                  .replaceAll('{a}', t.artist),
            )) {
              return;
            }
            await banWaveArtist(t.artist);
            if (ctx.mounted) {
              ScaffoldMessenger.of(ctx).showSnackBar(
                SnackBar(
                  content: Text(
                    tr('Исполнитель скрыт из волны: {a}')
                        .replaceAll('{a}', t.artist),
                  ),
                ),
              );
            }
            final cur = audio.current;
            if (audio.isWave &&
                cur != null &&
                matchesArtistName(cur.artist, t.artist)) {
              audio.skipToNext();
            }
          },
        ));
      }
    }

    return out;
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final inkSoft = ink.withValues(alpha: isDark ? 0.56 : 0.60);
    final dangerCol =
        isDark ? const Color(0xFFFF7A70) : const Color(0xFFD93829);
    final menuBg = isDark ? const Color(0xFF040405) : const Color(0xFFFFFFFF);
    final menuBorder = isDark
        ? Colors.white.withValues(alpha: 0.14)
        : const Color(0xFF111214).withValues(alpha: 0.11);
    final dividerCol = ink.withValues(alpha: isDark ? 0.08 : 0.09);
    final hovBg = isDark
        ? Colors.white.withValues(alpha: 0.08)
        : const Color(0xFF111214).withValues(alpha: 0.065);

    final entries = _buildEntries();
    final screen = MediaQuery.sizeOf(context);
    const menuW = 282.0;
    final itemCount = entries.where((e) => !e.isDivider).length;
    final divCount = entries.length - itemCount;
    final maxH = math.min(460.0, screen.height - 28.0);
    final estH = math.min(maxH, 54.0 + itemCount * 34.0 + divCount * 9.0 + 12.0);

    final openAbove = widget.anchor.dy + 8 + estH > screen.height - 14 &&
        widget.anchor.dy - 8 - estH > 14;
    final left = (widget.anchor.dx - menuW + 12)
        .clamp(12.0, math.max(12.0, screen.width - menuW - 12.0))
        .toDouble();
    final top = (openAbove
            ? (widget.anchor.dy - 8 - estH)
                .clamp(12.0, math.max(12.0, screen.height - estH - 12.0))
            : (widget.anchor.dy + 8)
                .clamp(12.0, math.max(12.0, screen.height - estH - 12.0)))
        .toDouble();

    final t = widget.track;

    return KeyboardListener(
      focusNode: _focus,
      onKeyEvent: (ev) {
        if (ev.logicalKey == LogicalKeyboardKey.escape) {
          widget.onDismiss();
        }
      },
      child: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: widget.onDismiss,
              onSecondaryTap: widget.onDismiss,
              child: const SizedBox.expand(),
            ),
          ),
          Positioned(
            left: left,
            top: top,
            width: menuW,
            child: AnimatedBuilder(
              animation: _anim,
              builder: (_, child) {
                final v = _anim.value;
                final dy = (openAbove ? 6.0 : -6.0) * (1.0 - v);
                return Opacity(
                  opacity: v,
                  child: Transform.translate(
                    offset: Offset(0, dy),
                    child: Transform.scale(
                      scale: 0.97 + 0.03 * v,
                      alignment: openAbove
                          ? Alignment.bottomRight
                          : Alignment.topRight,
                      child: child,
                    ),
                  ),
                );
              },
              child: Material(
                color: Colors.transparent,
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxHeight: maxH),
                  child: Container(
                    padding: const EdgeInsets.all(5),
                    decoration: BoxDecoration(
                      color: menuBg,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: menuBorder, width: 1),
                      boxShadow: isDark
                          ? const [
                              BoxShadow(
                                color: Color(0xEB000000),
                                blurRadius: 48,
                                offset: Offset(0, 20),
                              ),
                            ]
                          : const [
                              BoxShadow(
                                color: Color(0x1F111214),
                                blurRadius: 36,
                                offset: Offset(0, 14),
                              ),
                            ],
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        // Compact track header inside popover
                        Container(
                          padding: const EdgeInsets.fromLTRB(9, 7, 9, 9),
                          margin: const EdgeInsets.only(bottom: 4),
                          decoration: BoxDecoration(
                            border: Border(
                              bottom: BorderSide(color: dividerCol, width: 1),
                            ),
                          ),
                          child: Row(
                            children: [
                              ClipRRect(
                                borderRadius: BorderRadius.circular(6),
                                child: SizedBox.square(
                                  dimension: 32,
                                  child: t.artwork != null &&
                                          t.artwork!.isNotEmpty
                                      ? artImage(t.artwork!, size: 32)
                                      : ColoredBox(
                                          color: ink.withValues(alpha: 0.08),
                                          child: Icon(
                                            Icons.music_note_rounded,
                                            size: 16,
                                            color: inkSoft,
                                          ),
                                        ),
                                ),
                              ),
                              const SizedBox(width: 10),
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
                                        fontSize: 12.4,
                                        fontWeight: FontWeight.w700,
                                        color: ink,
                                      ),
                                    ),
                                    if (t.artist.trim().isNotEmpty) ...[
                                      const SizedBox(height: 1),
                                      Text(
                                        t.artist,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: inkSoft,
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ],
                          ),
                        ),
                        Flexible(
                          child: SingleChildScrollView(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                for (var i = 0; i < entries.length; i++)
                                  if (entries[i].isDivider)
                                    Container(
                                      height: 1,
                                      margin: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 4,
                                      ),
                                      color: dividerCol,
                                    )
                                  else
                                    _buildRow(
                                      idx: i,
                                      entry: entries[i],
                                      ink: ink,
                                      inkSoft: inkSoft,
                                      dangerCol: dangerCol,
                                      hovBg: hovBg,
                                    ),
                              ],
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
        ],
      ),
    );
  }

  Widget _buildRow({
    required int idx,
    required _TrackDropdownEntry entry,
    required Color ink,
    required Color inkSoft,
    required Color dangerCol,
    required Color hovBg,
  }) {
    final hov = _hoveredIdx == idx;
    final fg = entry.danger
        ? dangerCol
        : (hov ? ink : ink.withValues(alpha: 0.88));
    final icoCol = entry.danger ? dangerCol : (hov ? ink : inkSoft);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hoveredIdx = idx),
      onExit: (_) {
        if (_hoveredIdx == idx) setState(() => _hoveredIdx = -1);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: entry.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 110),
          height: 34,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: hov ? hovBg : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            children: [
              Icon(entry.icon, size: 15.5, color: icoCol),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  entry.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: hov ? FontWeight.w600 : FontWeight.w500,
                    color: fg,
                  ),
                ),
              ),
              if (entry.checked) ...[
                const SizedBox(width: 8),
                Icon(Icons.check_rounded, size: 15, color: ink),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
