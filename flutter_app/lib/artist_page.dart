// Профиль автора (SoundCloud / YouTube Music) and the track menu sheet.
import 'dart:async';
import 'dart:convert';
import 'album_page.dart' show openCatalogAlbum;
import 'api.dart';
import 'art.dart';
import 'client_album_resolver.dart' show ArtistAlbumSummary, fetchArtistAlbums;
import 'confirm_dialog.dart';
import 'desktop/desktop_theme_tokens.dart' show DesktopNavScope;
import 'i18n.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import 'library_page.dart' show addToPlaylistSheet, inLibrary, deleteFromLibrary;
import 'main.dart' show audio, TrackGroup, friendlyError, MiniPlayer;
import 'player_extras.dart' show PillSwitch;
import 'search_extras.dart' show SearchSpotlightCard;
import 'silk_wave.dart' show PolySilkWave;
import 'selection.dart';
import 'smart_wave.dart' show banWaveArtist, matchesArtistName, smartWave;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart';
import 'sync.dart' show syncVersion, toggleArtistFollowWithServer;
import 'together.dart' show Together;

void openArtist(BuildContext context, Track t) {
  if (t.artist.trim().isEmpty) return;
  final nav = DesktopNavScope.peek(context);
  if (nav != null) {
    nav.openArtistView(t.artist, source: t.source);
    return;
  }
  Navigator.of(context).push(MaterialPageRoute(
    builder: (_) => ArtistPage(name: t.artist, source: t.source == 'youtube' ? 'youtube' : 'soundcloud', seedSource: t.source, seedId: t.id),
  ));
}

/// The artist's own colours: a scheme seeded from their avatar (cached per URL).
final Map<String, Future<ColorScheme>> _schemes = {};
Future<ColorScheme>? artistScheme(String? avatar, Brightness b) {
  if (avatar == null) return null;
  return _schemes.putIfAbsent('$avatar|$b', () => ColorScheme.fromImageProvider(provider: artProvider(avatar, size: 64), brightness: b));
}

/// Wraps [child] in the artist's colour scheme once it is known.
class ArtistTheme extends StatelessWidget {
  const ArtistTheme({super.key, required this.avatar, required this.child});
  final String? avatar;
  final Widget child;
  @override
  Widget build(BuildContext context) {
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
  late String source = widget.source;
  late Future<Artist> page = widget.preloaded != null ? Future.value(widget.preloaded!) : _load();
  late Future<bool> following = _isFollowing(widget.source);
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
    final cur = await _isFollowing(source);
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
      following = _isFollowing(source);
    }
  }

  Future<Artist> _load() => artist(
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
                              items: const [(null, 'SoundCloud'), (null, 'YouTube Music')],
                              dense: true,
                              selected: source == 'youtube' ? 1 : 0,
                              onChanged: (i) {
                                sel.clear();
                                setState(() {
                                  source = i == 1 ? 'youtube' : 'soundcloud';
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
                          child: Padding(padding: EdgeInsets.all(32), child: Center(child: CircularProgressIndicator())),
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
      source == 'youtube' ? 'YouTube Music' : 'SoundCloud',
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
  final order = switch (source) {
    'youtube' => ['youtube'],
    'soundcloud' => ['soundcloud'],
    'bandcamp' => <String>[],
    _ => ['youtube', 'soundcloud'],
  };
  for (final src in order) {
    try {
      final a = await artist(source: src, name: query, seedId: null);
      if (a.tracks.isNotEmpty) return (a, src);
    } catch (_) {}
  }
  return null;
}

/// The track's own page on its service (YouTube Music / SoundCloud / Bandcamp).
String? sourceLink(Track t) {
  if (t.source == 'youtube') return 'https://music.youtube.com/watch?v=${Uri.encodeQueryComponent(t.id)}';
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
    m.showSnackBar(SnackBar(content: Text(tr('Скачано — играет и без интернета'))));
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
  } catch (_) {}
  downloadsVersion.value++;
}

void showTrackMenu(BuildContext context, Track t, {VoidCallback? onRemove, String? removeLabel, List<(IconData, String, VoidCallback)> extra = const []}) {
  showModalBottomSheet(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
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
            child: ListView(shrinkWrap: true, padding: EdgeInsets.zero, children: [
              ListTile(
                leading: ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: SizedBox.square(
                    dimension: compact ? 46 : 52,
                    child: t.artwork == null
                        ? ColoredBox(color: cs.surfaceContainerHigh, child: Icon(Icons.music_note_rounded, color: cs.onSurfaceVariant))
                        : artImage(t.artwork!),
                  ),
                ),
                title: Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w700)),
                subtitle: Text(t.artist, maxLines: 1, overflow: TextOverflow.ellipsis),
                tileColor: Colors.transparent,
              ),
              const Divider(),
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
                ListTile(tileColor: Colors.transparent, leading: const Icon(Icons.remove_circle_outline_rounded), title: Text(removeLabel ?? tr('Убрать из плейлиста'), maxLines: 2, overflow: TextOverflow.ellipsis), onTap: () {
                  Navigator.pop(ctx);
                  onRemove();
                }),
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
                  final next = Api.instance.signedIn ? await smartWave(seed: t) : const <Track>[];
                  final base = next.isNotEmpty ? next : await related(source: t.source, id: t.id);
                  return base.where((x) => x.source != t.source || x.id != t.id).toList();
                }
                final w = Api.instance.signedIn ? await smartWave(seed: t) : const <Track>[];
                final l = w.isNotEmpty
                    ? w.where((x) => x.source != t.source || x.id != t.id).toList()
                    : await related(source: t.source, id: t.id);
                await audio.playList([t, ...l], 0, more: moreSeeded, wave: false);
              }),
              ListTile(tileColor: Colors.transparent, leading: Icon(Icons.repeat_one_rounded, color: audio.loopOn(t) ? cs.primary : null), title: Text(tr('Слушать по кругу'), maxLines: 1, overflow: TextOverflow.ellipsis), trailing: audio.loopOn(t) ? Icon(Icons.check_rounded, color: cs.primary) : null, onTap: () {
                Navigator.pop(ctx);
                audio.setLoopOne(t);
              }),
              if (t.source != 'local') // a file from the phone is already on it
                FutureBuilder<bool>(
                  future: isDownloaded(source: t.source, id: t.id),
                  builder: (_, snap) => snap.data == true
                      ? ListTile(tileColor: Colors.transparent, leading: const Icon(Icons.download_done_rounded), title: Text(tr('Удалить загрузку'), maxLines: 1, overflow: TextOverflow.ellipsis), onTap: () async {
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
                        })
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
                      : ListTile(tileColor: Colors.transparent, leading: const Icon(Icons.delete_outline_rounded), title: Text(tr('Удалить из медиатеки'), maxLines: 2, overflow: TextOverflow.ellipsis), onTap: () {
                          Navigator.pop(ctx);
                          deleteFromLibrary(context, t);
                        }),
                ),
              ListTile(tileColor: Colors.transparent, leading: const Icon(Icons.playlist_add_rounded), title: Text(tr('В плейлист…'), maxLines: 1, overflow: TextOverflow.ellipsis), onTap: () {
                Navigator.pop(ctx);
                addToPlaylistSheet(context, t);
              }),
              if (t.artist.trim().isNotEmpty) ...[
                ListTile(tileColor: Colors.transparent, leading: const Icon(Icons.person_rounded), title: Text(tr('Профиль автора: {a}').replaceAll('{a}', t.artist), maxLines: 2, overflow: TextOverflow.ellipsis), onTap: () {
                  Navigator.pop(ctx);
                  openArtist(context, t);
                }),
                if (Api.instance.signedIn)
                  ListTile(tileColor: Colors.transparent, leading: const Icon(Icons.person_off_rounded), title: Text(tr('Не предлагать исполнителя'), maxLines: 2, overflow: TextOverflow.ellipsis), onTap: () async {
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
