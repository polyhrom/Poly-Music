// A playlist someone shared (music.polyhrome.online/p/<code>): listen right away or
// keep a copy in the library.
import 'dart:async' show unawaited;

import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:share_plus/share_plus.dart';

import 'api.dart';
import 'i18n.dart';
import 'library_page.dart' show PlaylistPage, PlaylistSearchPill, playlistsVersion, trackMatchesQuery;
import 'main.dart' show audio, TrackGroup, MiniPlayer;
import 'offline_manager.dart' show OfflineManager;
import 'selection.dart';
import 'settings_page.dart' show tick;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart';
import 'theme.dart' show isFlowSurfacePreset;
import 'ws_client.dart' show WsClient;

/// Shares one of my playlists as a link (server snapshot; same playlist → same link).
Future<void> sharePlaylist(BuildContext context, PlaylistInfo p) async {
  final m = ScaffoldMessenger.of(context);
  if (p.tracks.isEmpty) {
    m.showSnackBar(SnackBar(content: Text(tr('В плейлисте пока нет треков'))));
    return;
  }
  try {
    final url = await Api.instance.sharePlaylist(p.id, p.name, p.tracks);
    await SharePlus.instance.share(ShareParams(text: '${p.name} · ${tracksWordShare(p.tracks.length)}\n$url'));
  } on ApiException catch (e) {
    m.showSnackBar(SnackBar(content: Text(e.message)));
  }
}

String tracksWordShare(int n) => '$n ${plural(n, 'трек', 'трека', 'треков', 'track', 'tracks')}';

class SharedPlaylistPage extends StatefulWidget {
  const SharedPlaylistPage({super.key, required this.code});
  final String code;
  @override
  State<SharedPlaylistPage> createState() => _SharedPlaylistPageState();
}

class _SharedPlaylistPageState extends State<SharedPlaylistPage> {
  late final Future<(String, String, List<Track>)> _data = _load();
  bool _saving = false;
  String? _savedPlaylistId;
  bool? _liked;
  int _likes = 0;
  bool _searching = false;
  final _searchCtrl = TextEditingController();
  String _query = '';
  List<Track> _visibleTracks = const [];

  @override
  void dispose() {
    WsClient.instance.lastPlaylistLikeEvent.removeListener(_onWsPlaylistLike);
    WsClient.instance.unsubscribeTopic('playlist:${widget.code}');
    _searchCtrl.dispose();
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

  void _toggleSearch() {
    tick();
    setState(() {
      if (_searching) {
        _searching = false;
        _searchCtrl.clear();
        _query = '';
      } else {
        _searching = true;
      }
    });
  }

  @override
  void initState() {
    super.initState();
    WsClient.instance.subscribeTopic('playlist:${widget.code}');
    WsClient.instance.lastPlaylistLikeEvent.addListener(_onWsPlaylistLike);
    if (Api.instance.signedIn) {
      Api.instance.playlistLikes(widget.code).then((r) {
        if (mounted) setState(() { _liked = r['liked'] == true; _likes = (r['likes'] as num?)?.toInt() ?? 0; });
      }, onError: (_) {});
    }
  }

  Future<void> _toggleLike() async {
    if (!mounted) return;
    final was = _liked ?? false;
    setState(() { _liked = !was; _likes = _likes + (was ? -1 : 1); });
    try {
      final r = await Api.instance.togglePlaylistLike(widget.code);
      if (!mounted) return;
      setState(() { _liked = r['liked'] == true; _likes = (r['likes'] as num?)?.toInt() ?? _likes; });
    } catch (_) {
      if (!mounted) return;
      setState(() { _liked = was; _likes = _likes + (was ? 1 : -1); });
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('Не получилось — проверь интернет'))));
    }
  }

  Future<(String, String, List<Track>)> _load() async {
    final r = await Api.instance.sharedPlaylist(widget.code);
    // All at once (500 one-by-one bridge calls took seconds); the core accepts only
    // real ids of the three services, the rest drop out as null.
    final tracks = [
      for (final t in await Future.wait([
        for (final t in (r['tracks'] as List? ?? const []))
          if (t is Map<String, dynamic>)
            trackFromLink(
              source: t['source'] as String? ?? '',
              id: t['id'] as String? ?? '',
              title: t['title'] as String? ?? '',
              artist: t['artist'] as String? ?? '',
              artwork: t['artwork'] as String?,
            ).then<Track?>((x) => x, onError: (_) => null),
      ]))
        ?t,
    ];
    final name = r['name'] as String? ?? '';
    final owner = r['owner'] as String? ?? '';
    if (tracks.isNotEmpty) {
      try {
        final sig = [for (final t in tracks) '${t.source}:${t.id}'].join('|');
        final existing = await playlists();
        for (final p in existing) {
          if (p.name.trim() == name.trim() && p.tracks.length == tracks.length) {
            final pSig = [for (final t in p.tracks) '${t.source}:${t.id}'].join('|');
            if (pSig == sig) {
              _savedPlaylistId = p.id;
              break;
            }
          }
        }
      } catch (_) {}
    }
    return (name, owner, tracks);
  }

  void _openSavedPlaylist(String id) {
    if (!mounted) return;
    tick();
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => PlaylistPage(id: id)));
  }

  Future<void> _save(String name, List<Track> tracks) async {
    if (_savedPlaylistId != null) {
      _openSavedPlaylist(_savedPlaylistId!);
      return;
    }
    tick();
    setState(() => _saving = true);
    final m = ScaffoldMessenger.maybeOf(context);
    try {
      final p = await createPlaylist(name: name);
      await addTracksToPlaylist(id: p.id, tracks: tracks);
      unawaited(
        OfflineManager.instance.onTracksAddedToPlaylist(
          tracks,
          playlistId: p.id,
          playlistName: p.name,
        ),
      );
      if (mounted) {
        setState(() => _savedPlaylistId = p.id);
      }
      playlistsVersion.value++;
      if (!mounted) return;
      m?.showSnackBar(
        SnackBar(
          content: Text(tr('Плейлист «{name}» сохранён в медиатеку').replaceAll('{name}', name)),
          action: SnackBarAction(
            label: tr('Открыть'),
            onPressed: () {
              if (!mounted) return;
              _openSavedPlaylist(p.id);
            },
          ),
        ),
      );
    } catch (_) {
      if (mounted) {
        m?.showSnackBar(SnackBar(content: Text(tr('Не получилось сохранить'))));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final isFlow = isFlowSurfacePreset();
    final isDark = t.brightness == Brightness.dark;
    final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final flowInkSoft = flowInk.withValues(alpha: isDark ? 0.54 : 0.60);
    final flowInkMute = flowInk.withValues(alpha: isDark ? 0.40 : 0.46);
    final flowHairline = flowInk.withValues(alpha: isDark ? 0.10 : 0.11);
    final flowPriFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    return Scaffold(
      backgroundColor: isFlow ? flowBg : null,
      bottomNavigationBar: const SafeArea(top: false, child: Column(mainAxisSize: MainAxisSize.min, children: [MiniPlayer()])),
      appBar: AppBar(
        backgroundColor: isFlow ? flowBg : null,
        surfaceTintColor: isFlow ? Colors.transparent : null,
        scrolledUnderElevation: isFlow ? 0 : null,
        title: Text(
          tr('Плейлист'),
          style: isFlow
              ? TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.3,
                  color: flowInk,
                )
              : null,
        ),
        actions: [
          IconButton(
            tooltip: _searching ? tr('Закрыть поиск') : tr('Поиск в плейлисте'),
            icon: Icon(_searching ? Icons.close_rounded : Icons.search_rounded),
            onPressed: _toggleSearch,
          ),
          if (_liked != null)
            TextButton.icon(
              onPressed: _toggleLike,
              icon: Icon(
                _liked! ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                color: _liked! ? (isFlow ? const Color(0xFFE5484D) : Colors.redAccent) : null,
              ),
              label: Text(
                _likes > 0 ? '$_likes' : '',
                style: isFlow ? TextStyle(color: flowInk) : null,
              ),
            ),
        ],
      ),
      body: WithSelection(
        allTracks: () => _visibleTracks,
        builder: (context, sel) => FutureBuilder<(String, String, List<Track>)>(
          future: _data,
          builder: (context, snap) {
            if (snap.connectionState != ConnectionState.done) {
              _visibleTracks = const [];
              return const Center(child: PolyLiquidLoader());
            }
            if (snap.hasError || snap.data == null) {
              _visibleTracks = const [];
              return Center(child: Text(tr('Плейлист не найден или удалён')));
            }
            final (name, owner, tracks) = snap.data!;
            final isFiltering = _query.trim().isNotEmpty;
            final pairs = <(int, Track)>[
              for (var i = 0; i < tracks.length; i++)
                if (!isFiltering || trackMatchesQuery(tracks[i], _query)) (i, tracks[i]),
            ];
            _visibleTracks = [for (final pair in pairs) pair.$2];
            return CustomScrollView(slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                sliver: SliverList.list(children: [
                  if (isFlow) ...[
                    Text(
                      tr('ОБЩИЙ ПЛЕЙЛИСТ').toUpperCase(),
                      style: TextStyle(
                        fontSize: 9.5,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 1.5,
                        color: flowInkMute,
                      ),
                    ),
                    const SizedBox(height: 4),
                  ],
                  Text(
                    name,
                    style: isFlow
                        ? TextStyle(
                            fontSize: 26,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.75,
                            height: 1.08,
                            color: flowInk,
                          )
                        : t.textTheme.headlineMedium,
                  ),
                  const SizedBox(height: 4),
                  Text(
                    [tracksWordShare(tracks.length), if (owner.isNotEmpty) tr('от {name}').replaceAll('{name}', owner)].join(' · '),
                    style: TextStyle(color: isFlow ? flowInkSoft : t.colorScheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: 16),
                  Row(children: [
                    Expanded(
                      child: FilledButton.icon(
                        style: isFlow
                            ? FilledButton.styleFrom(
                                backgroundColor: flowInk,
                                foregroundColor: flowPriFg,
                                elevation: 0,
                                shape: const StadiumBorder(),
                                minimumSize: const Size.fromHeight(44),
                              )
                            : null,
                        onPressed: tracks.isEmpty ? null : () => audio.playList(tracks, 0, shuffle: false),
                        icon: const Icon(Icons.play_arrow_rounded, size: 20),
                        label: Text(tr('Слушать')),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: FilledButton.tonalIcon(
                        style: isFlow
                            ? FilledButton.styleFrom(
                                backgroundColor: _savedPlaylistId != null
                                    ? flowInk.withValues(alpha: isDark ? 0.12 : 0.08)
                                    : Colors.transparent,
                                foregroundColor: flowInk,
                                elevation: 0,
                                shape: StadiumBorder(
                                  side: BorderSide(
                                    color: flowInk.withValues(alpha: isDark ? 0.22 : 0.18),
                                    width: 1,
                                  ),
                                ),
                                minimumSize: const Size.fromHeight(44),
                              )
                            : (_savedPlaylistId != null
                                ? FilledButton.styleFrom(
                                    backgroundColor: t.colorScheme.primaryContainer,
                                    foregroundColor: t.colorScheme.onPrimaryContainer,
                                    side: BorderSide(color: t.colorScheme.primary.withValues(alpha: 0.45)),
                                  )
                                : null),
                        onPressed: tracks.isEmpty || _saving
                            ? null
                            : () => _save(name, tracks),
                        icon: _saving
                            ? const SizedBox(
                                width: 16,
                                height: 16,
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
                                  ? tr('Сохранено')
                                  : tr('Сохранить себе')),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  ]),
                  AnimatedSize(
                    duration: const Duration(milliseconds: 200),
                    curve: Curves.easeOutCubic,
                    alignment: Alignment.topCenter,
                    child: _searching && tracks.isNotEmpty
                        ? Padding(
                            padding: const EdgeInsets.only(top: 12),
                            child: PlaylistSearchPill(
                              controller: _searchCtrl,
                              hint: tr('Поиск в плейлисте'),
                              onChanged: (v) => setState(() => _query = v),
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                  if (isFlow) ...[
                    const SizedBox(height: 14),
                    Divider(height: 1, thickness: 1, color: flowHairline),
                    const SizedBox(height: 10),
                  ] else
                    const SizedBox(height: 16),
                ]),
              ),
              SliverPadding(
                padding: EdgeInsets.fromLTRB(16, 0, 16, sel.active ? 96 : 32),
                sliver: pairs.isEmpty
                    ? SliverToBoxAdapter(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Text(
                            tr('Ничего не найдено'),
                            textAlign: TextAlign.center,
                            style: TextStyle(color: t.colorScheme.onSurfaceVariant),
                          ),
                        ),
                      )
                    : TrackGroup(
                        tracks: _visibleTracks,
                        selection: sel,
                        sliver: true,
                        onPlay: (fi) => audio.playList(tracks, pairs[fi].$1),
                      ),
              ),
            ]);
          },
        ),
      ),
    );
  }
}
