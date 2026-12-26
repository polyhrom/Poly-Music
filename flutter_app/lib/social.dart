// Other people: their profile page (/u/<username> links open it), friends and the
// global people search. My own profile is published to the server as two views made
// on this phone with my privacy settings: as everyone sees it and as friends see it.
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:share_plus/share_plus.dart';

import 'api.dart';
import 'app_gradient.dart' show AppGradient, GradientBackdrop, glassTheme;
import 'art.dart';
import 'artist_page.dart' show ArtistPage, showTrackMenu;
import 'confirm_dialog.dart';
import 'desktop/desktop_theme_tokens.dart' show DesktopNavScope, DesktopNavTab;
import 'i18n.dart';
import 'library_page.dart' show topArtistsSheet;
import 'main.dart' show audio, MiniPlayer;
import 'optimistic.dart';
import 'profile_model.dart';
import 'profile_page.dart' show profileVersion;
import 'profile_view.dart';
import 'search_source_preset.dart' show normalizeArtistSource;
import 'shared_playlist_page.dart';
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart' show getSetting, setSetting, playlists;
import 'stats_tiles.dart';
import 'sync.dart' show canPublishProfileFor;
import 'theme.dart' show polyTheme, seed, themeFrom;
import 'together.dart' show Together, joinRoom, showTogetherSheet;
import 'ws_client.dart' show WsClient;

/// Validates and normalizes remote image URLs from other people's profiles using
/// the canonical allowlist & security checks in [sanitizeRemoteArtUrl].
String? _safeImg(Object? u) {
  if (u is! String) return null;
  final raw = u.startsWith('/avatars/') ? '$apiBase$u' : u;
  return sanitizeRemoteArtUrl(raw);
}

/// Walks a profile JSON from the server and drops image URLs we won't load.
Object? _sanitize(Object? v) {
  if (v is Map) {
    return {
      for (final e in v.entries)
        e.key.toString(): switch (e.key) {
          'avatar' || 'avatar_url' || 'banner_url' || 'artwork' || 'art' => _safeImg(e.value),
          'artworks' => [
              for (final a in (e.value is List ? e.value as List : const []))
                ?_safeImg(a),
            ],
          _ => _sanitize(e.value),
        },
    };
  }
  if (v is List) return [for (final x in v) _sanitize(x)];
  return v;
}

Profile profileFromServer(Map<String, dynamic> j) {
  final m = _sanitize(j) as Map<String, dynamic>;
  // The server sends joined_at in seconds.
  if (m['joined_at'] is int && (m['joined_at'] as int) < 100000000000) m['joined_at'] = (m['joined_at'] as int) * 1000;
  return Profile.fromJson(m);
}

ProfileUser _user(Map<String, dynamic> j) => ProfileUser.fromJson(_sanitize(j) as Map<String, dynamic>);

ProfileUser parseProfileUser(Map<String, dynamic> j) => _user(j);

final Map<String, Profile> _profileMemCache = {};

void invalidateProfileCache([String? handle]) {
  if (handle == null) {
    _profileMemCache.clear();
    _lastPublished = null;
  } else {
    _profileMemCache.remove(handle);
  }
}

/// The share link of a profile.
String profileLink(String username) => 'https://music.polyhrome.online/u/${Uri.encodeComponent(username)}';

// ───────────────────────── publishing my profile

String? _lastPublished;

/// Uploads my profile as everyone / friends see it (skipped when nothing changed
/// or before initial account sync finishes for a newly signed-in account).
Future<void> publishProfile(Profile own, ProfilePrivacy privacy) async {
  if (!await canPublishProfileFor(own.id)) return;
  Map<String, dynamic> view(bool friend) {
    final j = asSeenBy(own, privacy, isFriend: friend).toJson();
    // Local-only bits: comments and status aren't served.
    for (final k in ['comments', 'comments_total', 'activity', 'friend_state', 'following', 'followers', 'following_users', 'avatar_url', 'banner_url']) {
      j.remove(k);
    }
    return j;
  }

  // The layout of the blocks travels with the profile: visitors see my order, and a new
  // phone gets it back.
  List<String> order = const [];
  try {
    order = (jsonDecode(await getSetting(key: 'profile_order') ?? '[]') as List).cast<String>();
  } catch (_) {}
  Object? statsLayout;
  try {
    statsLayout = jsonDecode(await getSetting(key: 'stats_layout_v2') ?? 'null');
  } catch (_) {}
  final pub = view(false)
    ..['block_order'] = order
    ..['stats_layout'] = statsLayout;
  final fr = view(true)
    ..['block_order'] = order
    ..['stats_layout'] = statsLayout;
  // Playlists others can see get a public snapshot (the same as «Поделиться»), so
  // visitors can open and play them. Only the ones the friends view shows.
  final codes = await _playlistCodes(
    own.id,
    {for (final p in (fr['playlists'] as List? ?? const [])) (p as Map)['id'] as String},
  );
  if (!await canPublishProfileFor(own.id)) return;
  for (final v in [pub, fr]) {
    for (final p in (v['playlists'] as List? ?? const [])) {
      final code = codes[(p as Map)['id']];
      if (code != null) p['share_code'] = code;
    }
  }
  final body = {
    'public': pub,
    'friends': fr,
    // The server enforces these two itself (who sees my status, who sees / writes comments).
    'rules': {'comments': privacy.comments.name, 'activity': privacy.activity.name},
  };
  final key = jsonEncode(body);
  if (key == _lastPublished) return;
  if (!await canPublishProfileFor(own.id)) return;
  try {
    await Api.instance.putProfile(body);
    _lastPublished = key;
  } catch (_) {}
}

/// Share codes of my playlists, re-shared only when a playlist changed.
Future<Map<String, String>> _playlistCodes(int accountId, Set<String> ids) async {
  if (!await canPublishProfileFor(accountId)) return const {};
  Map<String, dynamic> cache = {};
  try {
    cache = jsonDecode(await getSetting(key: 'playlist_share_cache') ?? '{}') as Map<String, dynamic>;
  } catch (_) {}
  final out = <String, String>{};
  var changed = false;
  for (final p in await playlists()) {
    if (!ids.contains(p.id) || p.tracks.isEmpty) continue;
    if (!await canPublishProfileFor(accountId)) return out;
    final sig = '${p.name}|${[for (final t in p.tracks) '${t.source}:${t.id}'].join(',')}'.hashCode.toString();
    final hit = cache[p.id];
    if (hit is Map && hit['sig'] == sig && hit['code'] is String) {
      out[p.id] = hit['code'] as String;
      continue;
    }
    try {
      final url = await Api.instance.sharePlaylist(p.id, p.name, p.tracks);
      final code = Uri.parse(url).pathSegments.last;
      out[p.id] = code;
      cache[p.id] = {'sig': sig, 'code': code};
      changed = true;
    } catch (_) {}
  }
  if (changed && await canPublishProfileFor(accountId)) {
    await setSetting(key: 'playlist_share_cache', value: jsonEncode(cache));
  }
  return out;
}

// ───────────────────────── friends

/// A like on a profile comment — mine or anyone's profile. Shown at once; the request
/// runs behind (rolled back with a snackbar on failure). No profile reload: it used to
/// refetch the whole profile, which blinked and could drop the comment from view.
Future<void> toggleCommentLike(BuildContext context, ProfileComment c, bool liked) async {
  if (c.id < 0) return; // still being posted
  final m = ScaffoldMessenger.of(context);
  setLikeNow(c.id, liked);
  try {
    await Api.instance.toggleCommentLike(c.id);
  } catch (_) {
    setLikeNow(c.id, null);
    m.showSnackBar(SnackBar(content: Text(tr('Не получилось — проверь интернет'))));
  }
}

class Friends {
  Friends(this.friends, this.incoming, this.outgoing);
  final List<ProfileUser> friends, incoming, outgoing;
}

Future<Friends> loadFriends({bool cachedOnly = false, bool fallbackToCache = true}) async {
  final r = cachedOnly
      ? await Api.instance.cachedFriends() ?? (throw StateError('no saved copy'))
      : await Api.instance.friends(fallbackToCache: fallbackToCache);
  List<ProfileUser> l(String k) => [
        for (final u in (r[k] is List ? r[k] as List : const []))
          if (u is Map) _user(Map<String, dynamic>.from(u)),
      ];
  return Friends(l('friends'), l('incoming'), l('outgoing'));
}

Future<List<ProfileUser>> searchPeople(String q) async {
  final r = await Api.instance.searchUsers(q);
  return [
    for (final u in (r['users'] is List ? r['users'] as List : const []))
      if (u is Map) _user(Map<String, dynamic>.from(u)),
  ];
}

/// The friends sheet: my friends + incoming requests, and a search over everyone.
Future<void> showFriendsSheet(
  BuildContext context, {
  required String title,
  required List<ProfileUser> people,
  List<ProfileUser> requests = const [],
}) =>
    showPeopleSheet(
      context,
      title: title,
      people: people,
      requests: requests,
      search: searchPeople,
      onOpen: (u) => openUserProfile(context, u.handle, initial: u),
      onAcceptRequest: (u) async {
        await Api.instance.addFriend(u.handle);
        invalidateProfileCache();
        profileVersion.value++;
      },
      onDeclineRequest: (u) async {
        await Api.instance.removeFriend(u.handle);
        invalidateProfileCache();
        profileVersion.value++;
      },
    );

void openUserProfile(BuildContext context, String? username, {ProfileUser? initial}) {
  final target = (username != null && username.isNotEmpty) ? username : (initial?.handle ?? '');
  if (target.isEmpty) return;
  final nav = DesktopNavScope.peek(context);
  final me = Api.instance.account.value;
  if (me != null) {
    final isSelf = (me.username != null && me.username!.isNotEmpty && target == me.username) ||
        (me.id > 0 && (target == 'id:${me.id}' || initial?.id == me.id));
    if (isSelf) {
      nav?.selectTab(DesktopNavTab.profile);
      return;
    }
  }
  if (nav != null) {
    nav.openUserProfileView(target);
    return;
  }
  Navigator.of(context).push(MaterialPageRoute(builder: (_) => UserProfilePage(username: target, initial: initial)));
}

// ───────────────────────── visitor profile theme scope

final Map<String, ColorScheme> _visitorArtSchemes = {};

/// Scopes a visitor's (or previewed) profile page to a freshly derived Material 3 theme
/// and backdrop — completely isolated from the viewer's own accent and glass settings.
/// Places [Theme] OUTSIDE [GradientBackdrop] so backdrop surfaces and sheets/dialogs
/// launched from [builder]'s context inherit the visitor's palette cleanly, and reverts
/// in 0 ms when popped.
class VisitorProfileThemeScope extends StatefulWidget {
  const VisitorProfileThemeScope({
    super.key,
    required this.visitorTheme,
    this.pinnedShowcaseArt,
    required this.builder,
  });

  final AppGradient? visitorTheme;
  final String? pinnedShowcaseArt;
  final Widget Function(BuildContext context, bool hasGradient) builder;

  @override
  State<VisitorProfileThemeScope> createState() => _VisitorProfileThemeScopeState();
}

class _VisitorProfileThemeScopeState extends State<VisitorProfileThemeScope> {
  ColorScheme? _artScheme;
  String? _artSchemeUrl;

  AppGradient get _effectiveGrad {
    final raw = widget.visitorTheme ?? const AppGradient();
    if (raw.mode == 'pinned' &&
        widget.pinnedShowcaseArt != null &&
        widget.pinnedShowcaseArt!.startsWith('https://')) {
      return raw.copyWith(art: widget.pinnedShowcaseArt);
    }
    return raw;
  }

  @override
  void initState() {
    super.initState();
    _syncArtScheme();
  }

  @override
  void didUpdateWidget(covariant VisitorProfileThemeScope oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncArtScheme();
  }

  void _syncArtScheme() {
    final g = _effectiveGrad;
    final needsCoverScheme = (g.mode == 'pinned' || g.mode == 'track') &&
        g.accent == null &&
        g.color == null &&
        g.art != null &&
        g.art!.startsWith('https://');
    if (!needsCoverScheme) {
      _artScheme = null;
      _artSchemeUrl = null;
      return;
    }
    final url = g.art!;
    if (_visitorArtSchemes.containsKey(url)) {
      _artScheme = _visitorArtSchemes[url];
      _artSchemeUrl = url;
      return;
    }
    if (_artSchemeUrl == url) return;
    _artSchemeUrl = url;
    final inTest = WidgetsBinding.instance.runtimeType.toString().contains('Test');
    if (inTest) return;
    ColorScheme.fromImageProvider(
      provider: artProvider(url, size: 96),
      brightness: Brightness.dark,
      dynamicSchemeVariant: DynamicSchemeVariant.vibrant,
    ).timeout(const Duration(seconds: 4)).then((scheme) {
      if (_visitorArtSchemes.length >= 24) {
        _visitorArtSchemes.remove(_visitorArtSchemes.keys.first);
      }
      _visitorArtSchemes[url] = scheme;
      if (mounted && _artSchemeUrl == url) {
        setState(() => _artScheme = scheme);
      }
    }).catchError((_) {});
  }

  @override
  Widget build(BuildContext context) {
    final g = _effectiveGrad;
    final ThemeData freshBase;
    if (g.accent != null) {
      freshBase = polyTheme(g.accent!);
    } else if (g.mode == 'color' && g.color != null) {
      freshBase = polyTheme(g.color!);
    } else if ((g.mode == 'pinned' || g.mode == 'track') && _artScheme != null) {
      freshBase = themeFrom(_artScheme!);
    } else {
      freshBase = polyTheme(seed);
    }

    final hasGradient = g.on;
    final pageTheme = hasGradient ? glassTheme(freshBase, vivid: g.vivid) : freshBase;
    final solidSurface = freshBase.colorScheme.surface.withValues(alpha: 1.0);

    return Theme(
      data: pageTheme,
      child: ColoredBox(
        color: solidSurface,
        child: GradientBackdrop(
          override: g,
          fallbackArt: widget.pinnedShowcaseArt,
          child: Builder(
            builder: (themedCtx) => widget.builder(themedCtx, hasGradient),
          ),
        ),
      ),
    );
  }
}

// ───────────────────────── someone's profile

class UserProfilePage extends StatefulWidget {
  const UserProfilePage({super.key, required this.username, this.initial});
  final String username;
  final ProfileUser? initial;
  @override
  State<UserProfilePage> createState() => _UserProfilePageState();
}

class _UserProfilePageState extends State<UserProfilePage> {
  late Future<Profile> data;
  String? _friendRoomCode;
  bool _joiningOrCreatingRoom = false;
  bool busy = false;
  List<String> order = const [];
  /// The saved copy, shown at once on frame 0 while the fresh profile loads.
  Profile? _saved;
  StatsLayout _stats = StatsLayout.initial;
  /// Their record spins while they are listening.
  final _listening = ValueNotifier<bool>(false);
  bool _loadedNetwork = false;
  String? _wsProfileTopic;

  void _syncProfileTopic(int id) {
    final next = id > 0 ? 'profile:$id' : null;
    if (next == _wsProfileTopic) return;
    if (_wsProfileTopic != null) WsClient.instance.unsubscribeTopic(_wsProfileTopic!);
    _wsProfileTopic = next;
    if (next != null) WsClient.instance.subscribeTopic(next);
  }

  void _onWsSocialChanged() {
    if (!mounted) return;
    final ev = WsClient.instance.lastCommentEvent.value;
    final myPid = _saved?.id ?? 0;
    if (ev != null && ev['profile_id'] is num && myPid > 0 && (ev['profile_id'] as num).toInt() != myPid) {
      return;
    }
    unawaited(_silentRefresh());
  }

  void _onProfileVersionChanged() {
    if (!mounted) return;
    unawaited(_silentRefresh());
  }

  Future<void> _silentRefresh() async {
    try {
      final fresh = await _load(refresh: true);
      if (!mounted) return;
      setState(() => data = Future.value(fresh));
    } catch (_) {}
  }

  @override
  void dispose() {
    WsClient.instance.commentsVersion.removeListener(_onWsSocialChanged);
    profileVersion.removeListener(_onProfileVersionChanged);
    if (_wsProfileTopic != null) {
      WsClient.instance.unsubscribeTopic(_wsProfileTopic!);
      _wsProfileTopic = null;
    }
    _listening.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _saved = _profileMemCache[widget.username] ?? Profile.previewFromUser(widget.initial);
    if (_saved != null && _saved!.id > 0) {
      _syncProfileTopic(_saved!.id);
    }
    _listening.value = _saved?.activity?.kind == ActivityKind.listening;
    WsClient.instance.commentsVersion.addListener(_onWsSocialChanged);
    profileVersion.addListener(_onProfileVersionChanged);
    data = _load();
    _refreshFriendRoom(widget.username);
    Api.instance.cached('/api/u/${Uri.encodeComponent(widget.username)}').then((j) {
      if (j == null || !mounted || _loadedNetwork) return;
      try {
        final disk = profileFromServer(j);
        setState(() {
          _saved = disk.copyWith(
            theme: disk.theme ?? widget.initial?.theme,
            bannerUrl: disk.bannerUrl ?? widget.initial?.bannerUrl,
          );
          _profileMemCache[widget.username] = _saved!;
          _listening.value = _saved!.activity?.kind == ActivityKind.listening;
          if (order.isEmpty) order = [for (final x in (j['block_order'] is List ? j['block_order'] as List : const [])) if (x is String) x];
          _stats = StatsLayout.fromJson(j['stats_layout']);
        });
      } catch (_) {}
    });
  }

  void _refreshFriendRoom(String handle) {
    if (handle.isEmpty) return;
    Api.instance.roomOf(handle).then((r) {
      if (!mounted) return;
      final code = r['code'] as String?;
      if (code != _friendRoomCode) {
        setState(() => _friendRoomCode = code);
      }
    }, onError: (_) {});
  }

  Future<Profile> _load({bool refresh = false}) async {
    final j = await Api.instance.user(widget.username, refresh: refresh);
    _loadedNetwork = true;
    order = [for (final x in (j['block_order'] as List? ?? const [])) if (x is String) x];
    _stats = StatsLayout.fromJson(j['stats_layout']);
    final prof = profileFromServer(j);
    if (prof.id > 0) _syncProfileTopic(prof.id);
    _profileMemCache[widget.username] = prof;
    if (prof.handle.isNotEmpty) _profileMemCache[prof.handle] = prof;
    _saved = prof;
    _listening.value = prof.activity?.kind == ActivityKind.listening;
    _refreshFriendRoom(prof.handle.isNotEmpty ? prof.handle : widget.username);
    return prof;
  }

  void _reload() {
    if (!mounted) return;
    setState(() => data = _load(refresh: true));
  }

  Future<void> _listenTogetherWith(BuildContext ctx, Profile p) async {
    if (_joiningOrCreatingRoom) return;
    setState(() => _joiningOrCreatingRoom = true);
    final m = ScaffoldMessenger.of(ctx);
    final targetHandle = p.handle.isNotEmpty ? p.handle : widget.username;
    try {
      final latestCode = await Api.instance
          .roomOf(targetHandle)
          .then((r) => r['code'] as String?, onError: (_) => _friendRoomCode);
      if (mounted && latestCode != _friendRoomCode) {
        setState(() => _friendRoomCode = latestCode);
      }
      if (!ctx.mounted) return;
      if (latestCode != null && latestCode.isNotEmpty) {
        if (Together.instance.code != latestCode) {
          await joinRoom(ctx, latestCode);
        }
        if (ctx.mounted && Together.instance.active) {
          unawaited(showTogetherSheet(ctx));
        }
        return;
      }
      if (!Together.instance.active) {
        await Together.instance.create();
      }
      await Together.instance.invite(targetHandle);
      if (!ctx.mounted) return;
      m.showSnackBar(SnackBar(content: Text(tr('Приглашение отправлено'))));
      unawaited(showTogetherSheet(ctx));
    } on ApiException catch (e) {
      m.showSnackBar(SnackBar(
        content: Text(e.message == 'network' ? tr('Не получилось — проверь интернет') : e.message),
      ));
    } catch (_) {
      m.showSnackBar(SnackBar(content: Text(tr('Не получилось — проверь интернет'))));
    } finally {
      if (mounted) setState(() => _joiningOrCreatingRoom = false);
    }
  }

  Future<void> _friendAction(BuildContext ctx, Profile p) async {
    if (busy) return;
    final m = ScaffoldMessenger.maybeOf(ctx);
    final prevState = p.friendState;
    if (prevState == FriendState.friends || prevState == FriendState.outgoing) {
      if (!await showPolyConfirmDialog(
        ctx,
        title: prevState == FriendState.friends ? tr('Удалить из друзей?') : tr('Отменить заявку?'),
        message: prevState == FriendState.friends
            ? tr('Пользователь «{name}» будет удалён из списка друзей.').replaceAll('{name}', p.name)
            : tr('Отправленная заявка в друзья будет отменена.'),
      )) {
        return;
      }
      if (!mounted) return;
    }
    final nextState = switch (prevState) {
      FriendState.incoming => FriendState.friends,
      FriendState.none => FriendState.outgoing,
      FriendState.friends || FriendState.outgoing => FriendState.none,
    };
    final targetHandle = p.handle.isNotEmpty ? p.handle : widget.username;
    setState(() {
      busy = true;
      _saved = p.copyWith(friendState: nextState);
      data = Future.value(_saved!);
    });
    try {
      if (prevState == FriendState.none || prevState == FriendState.incoming) {
        await Api.instance.addFriend(targetHandle);
      } else {
        await Api.instance.removeFriend(targetHandle);
      }
      invalidateProfileCache();
      final fresh = await _load(refresh: true);
      profileVersion.value++;
      if (!mounted) return;
      setState(() {
        busy = false;
        _saved = fresh;
        data = Future.value(fresh);
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          busy = false;
          _saved = p.copyWith(friendState: prevState);
          data = Future.value(_saved!);
        });
      }
      if (ctx.mounted) {
        final msg = e is ApiException && e.message != 'network' ? e.message : tr('Не получилось — проверь интернет');
        m?.showSnackBar(SnackBar(content: Text(msg)));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<Profile>(
      future: data,
      builder: (context, snap) {
        final p = snap.data ?? _saved;
        final visitorTheme = p != null ? p.theme : widget.initial?.theme;
        final pinnedArt = p?.showcase?.firstOrNull?.artwork;
        final targetHandle = (p != null && p.handle.isNotEmpty) ? p.handle : widget.username;

        return VisitorProfileThemeScope(
          visitorTheme: visitorTheme,
          pinnedShowcaseArt: pinnedArt,
          builder: (themedCtx, hasGradient) {
            final solidSurface = Theme.of(themedCtx).colorScheme.surface.withValues(alpha: 1.0);
            return Scaffold(
              backgroundColor: hasGradient ? Colors.transparent : solidSurface,
              appBar: AppBar(backgroundColor: Colors.transparent),
              extendBodyBehindAppBar: true,
              body: p == null
                  ? (snap.hasError
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(24),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  snap.error is ApiException && (snap.error as ApiException).code == 'network'
                                      ? tr('Нет связи с сервером')
                                      : tr('Профиль не найден'),
                                  textAlign: TextAlign.center,
                                ),
                                const SizedBox(height: 12),
                                FilledButton.tonal(
                                  onPressed: _reload,
                                  child: Text(tr('Повторить')),
                                ),
                              ],
                            ),
                          ),
                        )
                      : const Center(child: PolyLiquidLoader()))
                  : Column(
                      children: [
                        Expanded(
                          child: ProfileView(
                            profile: p,
                            own: false,
                            statsLayout: _stats,
                            playing: _listening,
                            statsCover: p.activity?.track?.artwork,
                            onFriendAction: () => _friendAction(themedCtx, p),
                            onListenTogether: p.friendState == FriendState.friends
                                ? () => _listenTogetherWith(themedCtx, p)
                                : null,
                            friendInRoom: _friendRoomCode != null && _friendRoomCode!.isNotEmpty,
                            onShare: () => shareProfileLink(targetHandle, p.name),
                            onOpenFriends: () => showFriendsSheet(themedCtx, title: tr('Друзья'), people: p.friends ?? const []),
                            onOpenFollowers: () => showFriendsSheet(themedCtx, title: tr('Подписчики'), people: p.followers ?? const []),
                            onOpenFollowing: () => showSubscriptionsSheet(
                              themedCtx,
                              people: p.followingUsers ?? const [],
                              artists: p.followedArtists ?? const [],
                              own: false,
                              onOpenUser: (u) => openUserProfile(themedCtx, u.handle, initial: u),
                              onOpenArtist: (a) => Navigator.of(themedCtx).push(
                                MaterialPageRoute(
                                  builder: (_) => ArtistPage(
                                    name: a.name,
                                    source: normalizeArtistSource(a.source),
                                  ),
                                ),
                              ),
                            ),
                            onOpenUser: (u) => openUserProfile(themedCtx, u.handle, initial: u),
                            blockOrder: order,
                            onPlayTrack: (t) => playProfileTrack(t),
                            onTrackMenu: (t) => openProfileTrackMenu(themedCtx, t),
                            onStatsTap: p.stats == null ? null : () => topArtistsSheet(themedCtx, of: p.stats!.topArtists),
                            onOpenPlaylist: (pl) => pl.shareCode == null
                                ? ScaffoldMessenger.of(themedCtx).showSnackBar(SnackBar(
                                    content: Text(tr('Этот плейлист пока не опубликован — пусть владелец откроет свой профиль')),
                                  ))
                                : Navigator.of(themedCtx).push(MaterialPageRoute(builder: (_) => SharedPlaylistPage(code: pl.shareCode!))),
                            onOpenArtist: (a) => Navigator.of(themedCtx).push(
                                MaterialPageRoute(builder: (_) => ArtistPage(name: a.name, source: normalizeArtistSource(a.source)))),
                            onPostComment: (text) => postProfileComment(themedCtx, targetHandle, text).then((_) {
                              if (mounted) _reload();
                            }),
                            onDeleteComment: (c) => deleteProfileComment(themedCtx, c).then((ok) {
                              if (ok && mounted) _reload();
                            }),
                            onAllComments: () => showAllComments(
                              themedCtx,
                              targetHandle,
                              onChanged: () {
                                if (mounted) _reload();
                              },
                            ),
                            onToggleCommentLike: (c, liked) => toggleCommentLike(themedCtx, c, liked),
                            bottomPad: 72,
                          ),
                        ),
                        const SafeArea(top: false, child: MiniPlayer()),
                      ],
                    ),
            );
          },
        );
      },
    );
  }
}

/// «Поделиться» on a profile: its /u/ link (opens the profile in the app).
Future<void> shareProfileLink(String username, String name) => SharePlus.instance.share(ShareParams(
      text: tr('{name} в Poly Music — добавь в друзья: {url}').replaceAll('{name}', name).replaceAll('{url}', profileLink(username)),
    ));

// ───────────────────────── comments

Future<void> postProfileComment(BuildContext context, String username, String text) async {
  if (text.trim().isEmpty) return;
  final m = ScaffoldMessenger.of(context);
  final me = Api.instance.account.value;
  final pending = me == null
      ? null
      : PendingComment(
          username,
          ProfileComment(
            id: -DateTime.now().microsecondsSinceEpoch, // < 0 = not on the server yet
            author: ProfileUser(id: me.id, name: me.title, username: me.username, avatarUrl: me.avatarUrl),
            text: text.trim(),
            at: DateTime.now(),
          ));
  if (pending != null) addPending(pending);
  try {
    await Api.instance.postComment(username, text.trim());
    // Hidden as soon as the reloaded list has the server copy; dropped later anyway.
    if (pending != null) Future.delayed(const Duration(seconds: 30), () => dropPending(pending));
  } catch (e) {
    if (pending != null) dropPending(pending);
    m.showSnackBar(SnackBar(content: Text('$e'.contains('comments_closed') ? tr('Комментарии закрыты') : tr('Не получилось — проверь интернет'))));
  }
}

Future<bool> deleteProfileComment(BuildContext context, ProfileComment c) async {
  final m = ScaffoldMessenger.of(context);
  if (!await showPolyConfirmDialog(
    context,
    title: tr('Удалить комментарий?'),
    message: tr('Комментарий будет удалён безвозвратно.'),
  )) {
    return false;
  }
  try {
    await Api.instance.deleteComment(c.id);
    return true;
  } catch (_) {
    m.showSnackBar(SnackBar(content: Text(tr('Не получилось — проверь интернет'))));
    return false;
  }
}

/// «Все комментарии»: the whole list, older ones loaded as you scroll.
Future<void> showAllComments(BuildContext context, String username, {VoidCallback? onChanged}) => showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (ctx) => _AllComments(username: username, onChanged: onChanged),
    );

class _AllComments extends StatefulWidget {
  const _AllComments({required this.username, this.onChanged});
  final String username;
  final VoidCallback? onChanged;
  @override
  State<_AllComments> createState() => _AllCommentsState();
}

class _AllCommentsState extends State<_AllComments> {
  final items = <ProfileComment>[];
  bool loading = false, done = false;

  @override
  void initState() {
    super.initState();
    WsClient.instance.commentsVersion.addListener(_refreshHead);
    _more();
  }

  @override
  void dispose() {
    WsClient.instance.commentsVersion.removeListener(_refreshHead);
    super.dispose();
  }

  Future<void> _refreshHead() async {
    if (!mounted) return;
    try {
      final r = await Api.instance.comments(widget.username, refresh: true);
      final got = [for (final c in (r['comments'] as List? ?? const [])) ProfileComment.fromJson(_sanitize(c) as Map<String, dynamic>)];
      if (!mounted) return;
      setState(() {
        items
          ..clear()
          ..addAll(got);
        done = got.length < 50;
      });
    } catch (_) {}
  }

  Future<void> _more() async {
    if (loading || done) return;
    setState(() => loading = true);
    try {
      final r = await Api.instance.comments(widget.username, before: items.isEmpty ? null : items.last.id, refresh: true);
      if (!mounted) return;
      final got = [for (final c in (r['comments'] as List? ?? const [])) ProfileComment.fromJson(_sanitize(c) as Map<String, dynamic>)];
      items.addAll(got);
      done = got.length < 50;
    } catch (_) {
      done = true;
    }
    if (mounted) setState(() => loading = false);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final solidBg = Color.alphaBlend(cs.primaryContainer.withValues(alpha: 1.0), cs.surface.withValues(alpha: 1.0));
    final shortH = MediaQuery.sizeOf(context).height < 520;
    return DraggableScrollableSheet(
      initialChildSize: shortH ? .88 : .75,
      maxChildSize: .95,
      expand: false,
      builder: (context, ctrl) => NotificationListener<ScrollEndNotification>(
        onNotification: (n) {
          if (n.metrics.extentAfter < 300) _more();
          return false;
        },
        child: ListView(controller: ctrl, padding: const EdgeInsets.fromLTRB(16, 0, 16, 24), children: [
          Text(tr('Комментарии'), style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800)),
          const SizedBox(height: 8),
          for (final c in items)
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: c.author.avatarUrl == null
                  ? CircleAvatar(
                      backgroundColor: solidBg,
                      child: Text((c.author.name.isEmpty ? '?' : c.author.name).characters.first.toUpperCase()),
                    )
                  : CircleAvatar(
                      backgroundColor: solidBg,
                      foregroundImage: artProvider(c.author.avatarUrl!, size: 40),
                      child: Text((c.author.name.isEmpty ? '?' : c.author.name).characters.first.toUpperCase()),
                    ),
              title: Text(
                c.author.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              subtitle: Text(c.text),
              onTap: () => openUserProfile(context, c.author.handle, initial: c.author),
              trailing: c.canDelete
                  ? IconButton(
                      icon: const Icon(Icons.delete_outline_rounded),
                      onPressed: () async {
                        if (await deleteProfileComment(context, c)) {
                          if (mounted) setState(() => items.remove(c));
                          widget.onChanged?.call();
                        }
                      },
                    )
                  : null,
            ),
          if (loading) const Padding(padding: EdgeInsets.all(16), child: Center(child: PolyLiquidLoader())),
          if (!loading && items.isEmpty) Padding(padding: const EdgeInsets.all(24), child: Center(child: Text(tr('Пока никто не написал')))),
        ]),
      ),
    );
  }
}

// ───────────────────────── playing a track from a profile

/// Plays a showcase / «слушает» track (validated by the core like a shared link).
Future<void> playProfileTrack(ProfileTrack t) async {
  try {
    final track = await trackFromLink(source: t.source, id: t.id, title: t.title, artist: t.artist, artwork: t.artwork);
    await audio.playList([track], 0);
  } catch (_) {}
}

/// Opens the standard track context menu (`showTrackMenu`) for a profile showcase track.
Future<void> openProfileTrackMenu(BuildContext context, ProfileTrack t, {Track? knownTrack}) async {
  try {
    final track = knownTrack ??
        await trackFromLink(
          source: t.source,
          id: t.id,
          title: t.title,
          artist: t.artist,
          artwork: t.artwork,
        );
    if (!context.mounted) return;
    showTrackMenu(context, track);
  } catch (_) {}
}
