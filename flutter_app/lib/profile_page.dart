// The «Профиль» tab: everything the app already knows (account, local stats, playlists,
// liked tracks) assembled into a [Profile] and drawn by [ProfileView]. The page shows the
// finished profile; «Изменить» switches on the edit affordances.
// Bio, showcase, banner and privacy are kept on the phone for now (settings keys below) —
// friends, followers and comments need the account server and stay empty until it has them.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:path_provider/path_provider.dart';

import 'api.dart';
import 'app_gradient.dart' show AppGradient, GradientPicker, appGradient, saveAppGradient;
import 'art.dart' show artImage;
import 'artist_page.dart' show ArtistPage;
import 'confirm_dialog.dart';
import 'country_flag_picker.dart';
import 'crop_page.dart';
import 'i18n.dart';
import 'library_page.dart';
import 'listen_buckets.dart';
import 'main.dart' show audio;
import 'player_extras.dart' show favoritesVersion, PillSwitch;
import 'profile_model.dart';
import 'profile_rhythm_widget.dart' show rollingWeekToMonToSun;
import 'profile_view.dart';
import 'responsive.dart';
import 'search_source_preset.dart' show artistSourceDisplayLabel, normalizeArtistSource;
import 'settings_page.dart';
import 'social.dart';
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart';
import 'stats_tiles.dart';
import 'sync.dart' show cacheLocalAccountMeta, loadCachedAccountMeta, syncNow, toggleArtistFollowWithServer;
import 'theme.dart' show isFlowSurfacePreset, resolveAccentColor, themeAccent, wallpaperSeed;
import 'tile_order.dart';
import 'ws_client.dart' show WsClient;

const _bioKey = 'profile_bio_v1';
const _showcaseKey = 'profile_showcase_v1'; // JSON list of "source:id"
const _showcaseMetaKey = 'profile_showcase_meta_v1'; // JSON map "source:id" -> ProfileTrack
const _bannerKey = 'profile_banner_v1'; // path of the banner picture on the phone
const _bannerRemoved = 'removed'; // _bannerKey while «Убрать обложку» is on its way to the server
const _privacyKey = 'profile_privacy_v1';
const _cachedOwnProfileKey = 'cached_own_profile_v1';
const _showcaseMax = 5;

/// In-memory last-known own profile for instant 0-ms tab switches.
_Own? _memOwnCache;
int? _memOwnAccountId;

/// Clears cached own profile bundles (e.g. on sign-out or session expiry).
void resetOwnProfileMemoryCache() {
  _memOwnCache = null;
  _memOwnAccountId = null;
  _warm = null;
}

Future<T?> _safeCall<T>(FutureOr<T?> Function() fn) async {
  try {
    return await fn();
  } catch (_) {
    return null;
  }
}

AppGradient _currentOwnTheme([List<Track> showcase = const []]) {
  final g = appGradient.value;
  final accId = themeAccent.value;
  final syncedAcc = accId == 'system' ? wallpaperSeed : resolveAccentColor(accId);
  var effective = g.copyWith(
    accent: syncedAcc,
    clearAccent: syncedAcc == null,
  );
  if (effective.mode == 'pinned') {
    final firstArt = showcase.firstOrNull?.artwork;
    if (firstArt != null && firstArt.startsWith('https://')) {
      effective = effective.copyWith(art: firstArt);
    }
  }
  return effective;
}

Map<String, ProfileTrack> _parseShowcaseMeta(String? raw) {
  if (raw == null || raw.isEmpty) return const {};
  try {
    final decoded = jsonDecode(raw);
    if (decoded is! Map) return const {};
    final out = <String, ProfileTrack>{};
    for (final entry in decoded.entries) {
      if (entry.value is Map) {
        out[entry.key.toString()] = ProfileTrack.fromJson(
          Map<String, dynamic>.from(entry.value as Map),
        );
      }
    }
    return out;
  } catch (_) {
    return const {};
  }
}

Future<Track> _hydrateShowcaseTrack(ProfileTrack pt) async {
  final linked = await _safeCall(
    () => trackFromLink(
      source: pt.source,
      id: pt.id,
      title: pt.title,
      artist: pt.artist,
      artwork: pt.artwork,
    ),
  );
  if (linked != null) {
    if (linked.durationSec > 0 || pt.durationSec <= 0) return linked;
    return Track(
      source: linked.source,
      id: linked.id,
      title: linked.title,
      artist: linked.artist,
      artwork: linked.artwork ?? pt.artwork,
      durationSec: pt.durationSec,
      url: linked.url,
    );
  }
  return Track(
    source: pt.source,
    id: pt.id,
    title: pt.title,
    artist: pt.artist,
    artwork: pt.artwork,
    durationSec: pt.durationSec,
    url: '',
  );
}

_Own _synthesizeFallbackOwn(Account? rawAcc) {
  final acc = rawAcc ?? Account(const {'id': 0});
  final canComment = (acc.username != null && acc.username!.isNotEmpty) || acc.id > 0;
  final profile = Profile(
    id: acc.id,
    name: acc.title,
    username: acc.username,
    avatarUrl: acc.avatarUrl,
    bannerUrl: acc.bannerUrl,
    tester: acc.tester,
    theme: _currentOwnTheme(),
    activity: const ProfileActivity(kind: ActivityKind.online),
    showcase: const [],
    playlists: const [],
    friends: const [],
    friendsCount: 0,
    followersCount: 0,
    followingCount: 0,
    comments: const [],
    commentsTotal: 0,
    canComment: canComment,
    joinedAt: acc.createdAt,
    followedArtists: const [],
  );
  return _Own(profile, const ProfilePrivacy(), const [], const []);
}

/// Bumped when something shown on the profile changes outside the profile tab
/// (privacy edited in Settings).
final profileVersion = ValueNotifier<int>(0);

Future<ProfilePrivacy> loadPrivacy() async {
  try {
    final raw = await _safeCall(() => getSetting(key: _privacyKey));
    if (raw == null || raw.isEmpty) return const ProfilePrivacy();
    return ProfilePrivacy.fromJson(jsonDecode(raw) as Map<String, dynamic>);
  } catch (_) {
    return const ProfilePrivacy();
  }
}

Future<void> savePrivacy(ProfilePrivacy p) async {
  await _safeCall(() => setSetting(key: _privacyKey, value: jsonEncode(p.toJson())));
  profileVersion.value++;
  syncNow(); // the web version reads it from the account
}

/// Settings → Конфиденциальность → who sees what on the profile.
Future<void> openPrivacySettings(BuildContext context) async {
  final initial = await loadPrivacy();
  if (!context.mounted) return;
  await Navigator.of(context).push(MaterialPageRoute(
    builder: (ctx) => PrivacySettingsPage(
      initial: initial,
      onChanged: savePrivacy,
      showLobbyPrivacy: true,
      onPreview: () => Navigator.of(ctx).push(MaterialPageRoute(builder: (_) => const _PreviewPage())),
    ),
  ));
}

/// The own profile assembled from local data.
/// Started a few seconds after launch, so the first open of the tab is instant.
Future<_Own>? _warm;
void prewarmProfile() => _warm ??= _loadOwn();

@visibleForTesting
Future<Profile> loadOwnProfileForTest() async => (await _loadOwn(network: false)).profile;

/// [network] false: the server parts (friends, comments, block order) come from the
/// last saved answers — shown at once while the fresh ones load.
Future<_Own> _loadOwn({bool network = true}) async {
  var acc = Api.instance.account.value;
  if ((acc == null || (acc.id <= 0 && (acc.username == null || acc.username!.isEmpty))) && Api.instance.signedIn) {
    final cachedAcc = await loadCachedAccountMeta();
    if (cachedAcc != null) acc = cachedAcc;
  }
  acc ??= Account(const {'id': 0});
  if (acc.id > 0 || (acc.username != null && acc.username!.isNotEmpty)) {
    unawaited(cacheLocalAccountMeta(acc));
  }

  // Everything at once: these are independent (local DB, settings, server/cache calls).
  final stF = _safeCall(() => stats());
  final topF = _safeCall(() => topArtists(limit: 5));
  final plsF = _safeCall(() => playlists());
  final favsF = _safeCall(() => favorites());
  final flwF = _safeCall(() => followed());
  final bucketsF = _safeCall(() => listenBuckets());
  final bioF = _safeCall(() => getSetting(key: _bioKey));
  final bannerF = _safeCall(() => getSetting(key: _bannerKey));
  final privacyF = loadPrivacy();
  final pinnedF = _safeCall(() => getSetting(key: _showcaseKey));
  final showcaseMetaF = _safeCall(() => getSetting(key: _showcaseMetaKey));
  final cachedOwnRawF = _safeCall(() => getSetting(key: _cachedOwnProfileKey));

  // My profile as the server serves it: comments, friends, and the saved block layout.
  final myHandle = (acc.username != null && acc.username!.isNotEmpty)
      ? acc.username!
      : (acc.id > 0 ? 'id:${acc.id}' : null);

  var networkFailed = false;
  late final Future<Friends?> frF;
  late final Future<Map<String, dynamic>?> srvF;
  if (!network) {
    frF = _safeCall(() => loadFriends(cachedOnly: true));
    srvF = myHandle == null ? Future<Map<String, dynamic>?>.value() : _safeCall(() => Api.instance.cachedUser(myHandle));
  } else if (myHandle != null) {
    frF = () async {
      try {
        return await loadFriends(fallbackToCache: false);
      } catch (_) {
        networkFailed = true;
        return _safeCall(() => loadFriends(cachedOnly: true));
      }
    }();
    srvF = () async {
      try {
        return await Api.instance.user(myHandle, refresh: true, fallbackToCache: false);
      } catch (_) {
        networkFailed = true;
        return _safeCall(() => Api.instance.cachedUser(myHandle));
      }
    }();
  } else if (Api.instance.signedIn) {
    frF = () async {
      try {
        return await loadFriends(fallbackToCache: false);
      } catch (_) {
        networkFailed = true;
        return _safeCall(() => loadFriends(cachedOnly: true));
      }
    }();
    srvF = Future<Map<String, dynamic>?>.value();
  } else {
    frF = Future<Friends?>.value();
    srvF = Future<Map<String, dynamic>?>.value();
  }

  await _safeCall(() => TileOrder.instance.load());

  Profile? cachedOwnP;
  final rawCachedOwn = await cachedOwnRawF;
  if (rawCachedOwn != null && rawCachedOwn.isNotEmpty) {
    try {
      final decoded = jsonDecode(rawCachedOwn);
      if (decoded is Map) {
        final parsed = Profile.fromJson(Map<String, dynamic>.from(decoded));
        if (acc.id == 0 || parsed.id == 0 || parsed.id == acc.id) {
          cachedOwnP = parsed;
        }
      }
    } catch (_) {}
  }

  final st = await stF;
  final top = await topF ?? const <(String, int)>[];
  final plsLoaded = await plsF;
  final rawPls = plsLoaded ?? const <PlaylistInfo>[];
  final plOrder = {for (var i = 0; i < TileOrder.instance.order.length; i++) TileOrder.instance.order[i]: i};
  final pls = List<PlaylistInfo>.of(rawPls)
    ..sort((a, b) => (plOrder[a.id] ?? 9999).compareTo(plOrder[b.id] ?? 9999));
  final favs = await favsF ?? const <Track>[];
  final flwLoaded = await flwF;
  final flw = flwLoaded ?? const <FollowedArtist>[];
  final (week, parts) = await bucketsF ?? (null, null);
  final fr = await frF;
  final srv = await srvF;
  Profile? srvP;
  if (srv != null) {
    try {
      srvP = profileFromServer(srv);
    } catch (_) {}
  }
  final srvOrder = [for (final x in (srv?['block_order'] is List ? srv!['block_order'] as List : const [])) if (x is String) x];
  final bio = await bioF;
  final banner = await bannerF;
  final privacy = await privacyF;
  List<String> pinned;
  try {
    pinned = (jsonDecode(await pinnedF ?? '') as List).whereType<String>().toList();
  } catch (_) {
    pinned = const [];
  }

  final byKey = {for (final t in favs) '${t.source}:${t.id}': t};
  final persistedMeta = _parseShowcaseMeta(await showcaseMetaF);
  final metaLookup = <String, ProfileTrack>{};
  for (final pt in cachedOwnP?.showcase ?? const <ProfileTrack>[]) {
    metaLookup['${pt.source}:${pt.id}'] = pt;
  }
  for (final pt in srvP?.showcase ?? const <ProfileTrack>[]) {
    metaLookup['${pt.source}:${pt.id}'] = pt;
  }
  metaLookup.addAll(persistedMeta);

  final showcase = <Track>[];
  var metaNeedsPersist = false;
  for (final k in pinned) {
    if (showcase.length >= _showcaseMax) break;
    final fav = byKey[k];
    if (fav != null) {
      showcase.add(fav);
      continue;
    }
    final fallbackPt = metaLookup[k];
    if (fallbackPt != null) {
      showcase.add(await _hydrateShowcaseTrack(fallbackPt));
      if (!persistedMeta.containsKey(k)) {
        metaNeedsPersist = true;
      }
    }
  }
  if (metaNeedsPersist && showcase.isNotEmpty) {
    final mergedMeta = <String, dynamic>{
      for (final t in showcase) '${t.source}:${t.id}': _pt(t).toJson(),
    };
    unawaited(_safeCall(() => setSetting(key: _showcaseMetaKey, value: jsonEncode(mergedMeta))));
  }
  final localBannerOk = !kIsWeb &&
      banner != null &&
      banner.isNotEmpty &&
      banner != _bannerRemoved &&
      banner.contains('/banner_') &&
      File(banner).existsSync();
  final serverBanner = acc.bannerUrl ?? srvP?.bannerUrl ?? cachedOwnP?.bannerUrl;
  final bannerUrl = banner == _bannerRemoved ? null : localBannerOk ? Uri.file(banner).toString() : serverBanner;

  final localPlaylists = [
    for (final p in pls)
      ProfilePlaylist(
        id: p.id,
        name: p.name,
        trackCount: p.tracks.length,
        artworks: switch (TileOrder.instance.playlistCover(p.id)) {
          final custom? when custom.startsWith('/') => ['$apiBase$custom'],
          final custom? => [custom],
          null => [for (final t in p.tracks) if (t.artwork != null) t.artwork!].take(4).toList(),
        },
      ),
  ];

  final profile = Profile(
    id: acc.id != 0 ? acc.id : (srvP?.id ?? cachedOwnP?.id ?? 0),
    name: acc.id != 0 || (acc.displayName != null && acc.displayName!.isNotEmpty) || (acc.username != null && acc.username!.isNotEmpty)
        ? acc.title
        : (srvP?.name ?? cachedOwnP?.name ?? acc.title),
    username: acc.username ?? srvP?.username ?? cachedOwnP?.username,
    avatarUrl: acc.avatarUrl ?? srvP?.avatarUrl ?? cachedOwnP?.avatarUrl,
    bannerUrl: bannerUrl,
    tester: acc.tester || (srvP?.tester ?? false) || (cachedOwnP?.tester ?? false),
    bio: bio ?? srvP?.bio ?? cachedOwnP?.bio,
    theme: _currentOwnTheme(showcase),
    activity: const ProfileActivity(kind: ActivityKind.online),
    showcase: showcase.isNotEmpty
        ? [for (final t in showcase) _pt(t)]
        : (pinned.isNotEmpty && cachedOwnP?.showcase != null ? cachedOwnP!.showcase : const []),
    stats: st != null
        ? ProfileStats(
            hours: st.hours,
            plays: st.plays,
            topArtists: top,
            weekHours: (week != null && week.length == 7
                    ? rollingWeekToMonToSun(week)
                    : null) ??
                srvP?.stats?.weekHours ??
                cachedOwnP?.stats?.weekHours,
            dayParts: parts ?? srvP?.stats?.dayParts ?? cachedOwnP?.stats?.dayParts,
          )
        : cachedOwnP?.stats,
    playlists: plsLoaded != null ? localPlaylists : (cachedOwnP?.playlists ?? const []),
    friends: fr?.friends ?? srvP?.friends ?? cachedOwnP?.friends ?? const [],
    followers: fr?.incoming ?? srvP?.followers ?? cachedOwnP?.followers ?? const [],
    followingUsers: fr?.outgoing ?? srvP?.followingUsers ?? cachedOwnP?.followingUsers ?? const [],
    friendsCount: fr?.friends.length ?? srvP?.friendsCount ?? cachedOwnP?.friendsCount ?? 0,
    // Like VK: requests sent to me are followers, my unanswered requests are follows.
    followersCount: fr?.incoming.length ?? srvP?.followersCount ?? cachedOwnP?.followersCount ?? 0,
    followingCount: fr?.outgoing.length ?? srvP?.followingCount ?? cachedOwnP?.followingCount ?? 0,
    comments: srvP?.comments ?? cachedOwnP?.comments ?? const [],
    commentsTotal: srvP?.commentsTotal ?? cachedOwnP?.commentsTotal ?? 0,
    canComment: myHandle != null,
    joinedAt: acc.createdAt ?? srvP?.joinedAt ?? cachedOwnP?.joinedAt,
    followedArtists: flwLoaded != null
        ? () {
            final seen = <String>{};
            final list = <ProfileArtist>[];
            for (final a in flw) {
              final k = a.name.trim().toLowerCase();
              if (k.isEmpty || !seen.add(k)) continue;
              list.add(ProfileArtist(source: a.source, name: a.name, avatar: a.avatar));
            }
            return list;
          }()
        : (cachedOwnP?.followedArtists ?? const []),
  );

  // Persist local stale-while-revalidate snapshot so next cold/offline open has full data.
  if (!networkFailed || cachedOwnP == null) {
    unawaited(_safeCall(() => setSetting(key: _cachedOwnProfileKey, value: jsonEncode(profile.toJson()))));
  }
  // Others see this profile through the server, as filtered here by my privacy settings.
  if (network && !networkFailed && myHandle != null) {
    unawaited(publishProfile(profile, privacy));
  }

  final out = _Own(
    profile,
    privacy,
    showcase,
    favs,
    fr?.incoming ?? const [],
    srvOrder,
    fr?.outgoing ?? const [],
    network && networkFailed,
  );
  _memOwnCache = out;
  _memOwnAccountId = acc.id;
  return out;
}

ProfileTrack _pt(Track t) => ProfileTrack(
    source: t.source, id: t.id, title: t.title, artist: t.artist, artwork: t.artwork, durationSec: t.durationSec);

class ProfilePage extends StatefulWidget {
  const ProfilePage({super.key});
  @override
  State<ProfilePage> createState() => _ProfilePageState();
}

class _ProfilePageState extends State<ProfilePage> {
  late _Own _current = _initialOwn();
  Future<_Own>? _inflight;
  int _loadSeq = 0;
  bool editing = false;
  bool _scrolled = false;

  _Own _initialOwn() {
    final acc = Api.instance.account.value;
    final accId = acc?.id ?? 0;
    if (_memOwnCache != null && _memOwnAccountId == accId) {
      return _memOwnCache!;
    }
    return _synthesizeFallbackOwn(acc);
  }

  /// Stale-while-revalidate: renders frame 0 synchronously, updates from local cache in a
  /// few milliseconds, then refreshes live server data in the background without ever
  /// hiding Profile or Settings behind a spinner.
  Future<_Own> _startLoad({bool prewarmed = false}) {
    final seq = ++_loadSeq;
    var networkDone = false;
    _safeCall(() => _loadOwn(network: false)).then((quick) {
      if (!mounted || seq != _loadSeq || networkDone || quick == null) return;
      setState(() {
        // Keep a known offline indicator during manual retry until live network answers.
        _current = _current.offline ? quick.withOffline(true) : quick;
      });
    });
    final full = (prewarmed ? _warm : null) ?? _loadOwn(network: true);
    if (prewarmed) _warm = null;
    final tracked = full.then((d) {
      networkDone = true;
      if (mounted && seq == _loadSeq) {
        setState(() => _current = d);
      }
      return d;
    }, onError: (_) {
      networkDone = true;
      if (mounted && seq == _loadSeq) {
        setState(() => _current = _current.withOffline(true));
      }
      return _current;
    });
    _inflight = tracked;
    return tracked;
  }

  List<String> order = const [];
  StatsLayout statsLayout = StatsLayout.initial;
  /// The record in «Прослушано» spins while music plays.
  final playing = ValueNotifier<bool>(false);
  final _subs = <StreamSubscription<dynamic>>[];
  String? _wsProfileTopic;

  List<Listenable> get _sources => [
        Api.instance.account,
        profileVersion,
        favoritesVersion,
        playlistsVersion,
        appGradient,
        themeAccent,
      ];

  void _syncWsProfileSub() {
    final uid = Api.instance.account.value?.id ?? 0;
    final next = uid > 0 ? 'profile:$uid' : null;
    if (next == _wsProfileTopic) return;
    if (_wsProfileTopic != null) WsClient.instance.unsubscribeTopic(_wsProfileTopic!);
    _wsProfileTopic = next;
    if (next != null) WsClient.instance.subscribeTopic(next);
  }

  @override
  void initState() {
    super.initState();
    _syncWsProfileSub();
    final initialFuture = _startLoad(prewarmed: true);
    playing.value = audio.player.playing;
    _subs.add(audio.player.playingStream.listen((v) => playing.value = v));
    // The record's label follows the track.
    _subs.add(audio.mediaItem.listen((_) {
      if (mounted) setState(() {});
    }));
    _safeCall(() => getSetting(key: 'stats_layout_v2')).then((v) {
      if (v == null || !mounted) return;
      try {
        setState(() => statsLayout = StatsLayout.fromJson(jsonDecode(v)));
      } catch (_) {}
    });
    _safeCall(() => getSetting(key: 'profile_order')).then((v) async {
      if (!mounted) return;
      if (v == null) {
        // Nothing on this phone yet: take the layout saved with the profile.
        final d = await initialFuture;
        if (!mounted || d.serverOrder.isEmpty) return;
        setState(() => order = d.serverOrder);
        unawaited(_safeCall(() => setSetting(key: 'profile_order', value: jsonEncode(d.serverOrder))));
        return;
      }
      try {
        setState(() => order = (jsonDecode(v) as List).whereType<String>().toList());
      } catch (_) {}
    });
    for (final l in _sources) {
      l.addListener(_reload);
    }
  }

  @override
  void dispose() {
    if (_wsProfileTopic != null) {
      WsClient.instance.unsubscribeTopic(_wsProfileTopic!);
      _wsProfileTopic = null;
    }
    for (final sub in _subs) {
      sub.cancel();
    }
    playing.dispose();
    for (final l in _sources) {
      l.removeListener(_reload);
    }
    super.dispose();
  }

  void _reload() {
    if (!mounted) return;
    _syncWsProfileSub();
    final acc = Api.instance.account.value;
    if ((acc?.id ?? 0) != _current.profile.id) {
      setState(() => _current = _initialOwn());
    }
    _startLoad();
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(msg)));
  }

  /// Name and username live on the account server.
  Future<void> _editName() async {
    final acc = Api.instance.account.value;
    if (acc == null) return;
    final res = await showDialog<(String, String)>(
      context: context,
      builder: (_) => _EditProfileNameDialog(
        initialName: acc.displayName ?? '',
        initialUser: acc.username ?? '',
      ),
    );
    if (res == null || !mounted) return;
    final (n, u) = res;
    try {
      await Api.instance.updateProfile(displayName: n.isEmpty ? null : n, username: u.isEmpty ? null : u);
      await Api.instance.refreshMe();
    } on ApiException catch (e) {
      if (!mounted) return;
      _snack(e.message);
    }
    if (!mounted) return;
    _reload();
  }

  Future<void> _editBio(_Own d) async {
    final res = await showDialog<String>(
      context: context,
      builder: (_) => _EditProfileBioDialog(initialBio: d.profile.bio ?? ''),
    );
    if (res == null || !mounted) return;
    await setSetting(key: _bioKey, value: res);
    if (!mounted) return;
    _reload();
  }

  /// Banner: a picture from the gallery, copied into the app's own folder; or removed.
  Future<void> _editBanner(_Own d) async {
    final has = d.profile.bannerUrl != null;
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      backgroundColor: isFlow ? flowBg : null,
      shape: isFlow
          ? RoundedRectangleBorder(
              borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
              side: BorderSide(color: flowInk.withValues(alpha: isDark ? 0.14 : 0.12)),
            )
          : null,
      builder: (ctx) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            tileColor: Colors.transparent,
            leading: const Icon(Icons.photo_library_rounded),
            title: Text(tr('Выбрать фото для обложки')),
            onTap: () => Navigator.pop(ctx, 'pick'),
          ),
          if (has)
            ListTile(
              tileColor: Colors.transparent,
              leading: const Icon(Icons.delete_outline_rounded),
              title: Text(tr('Убрать обложку')),
              onTap: () => Navigator.pop(ctx, 'remove'),
            ),
        ]),
      ),
    );
    if (choice == null) return;
    if (choice == 'remove') {
      if (!mounted) return;
      if (!await showPolyConfirmDialog(
        context,
        title: tr('Убрать обложку профиля?'),
        message: tr('Текущая обложка профиля будет удалена.'),
      )) {
        return;
      }
    }
    final old = await getSetting(key: _bannerKey);
    String? fresh;
    try {
      if (choice == 'remove') {
        await setSetting(key: _bannerKey, value: _bannerRemoved);
        _reload();
        await Api.instance.removeBanner();
        await setSetting(key: _bannerKey, value: '');
      } else if (kIsWeb) {
        final res = await FilePicker.pickFiles(type: FileType.image);
        if (res.isEmpty) return;
        final bytes = await res.first.readAsBytes();
        await Api.instance.uploadBanner(bytes);
        _reload();
      } else {
        if (!mounted) return;
        final croppedPath = await pickAndCrop(context, shape: CropShape.rect, aspectRatio: 3, maxWidth: 1024, maxHeight: 1024);
        if (croppedPath == null) return;
        try {
          final bytes = await File(croppedPath).readAsBytes();
          final dir = await getApplicationSupportDirectory();
          fresh = '${dir.path}/banner_${DateTime.now().millisecondsSinceEpoch}.jpg';
          await File(croppedPath).copy(fresh);
          await setSetting(key: _bannerKey, value: fresh);
          _reload();
          await Api.instance.uploadBanner(bytes);
        } finally {
          await cleanupTempCropFile(croppedPath);
        }
      }
      if (!kIsWeb && old != null && old.isNotEmpty && old != _bannerRemoved) {
        try {
          final supportDir = (await getApplicationSupportDirectory()).path;
          final f = File(old);
          if (f.parent.path == supportDir && f.uri.pathSegments.last.startsWith('banner_')) {
            await f.delete();
          }
        } catch (_) {}
      }
    } catch (e) {
      await setSetting(key: _bannerKey, value: old ?? '');
      if (fresh != null) {
        try {
          await File(fresh).delete();
        } catch (_) {}
      }
      _reload();
      if (!mounted) return;
      _snack(e is ApiException
          ? (e.message == 'network' ? tr('Не получилось — проверь интернет') : e.message)
          : tr('Не получилось открыть картинку'));
    }
  }

  /// Pick up to [_showcaseMax] tracks (from favorites or global search) for the showcase.
  Future<void> _editShowcase(_Own d) async {
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final res = await showModalBottomSheet<List<Track>>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      backgroundColor: isFlow ? flowBg : null,
      shape: isFlow
          ? RoundedRectangleBorder(
              borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
              side: BorderSide(color: flowInk.withValues(alpha: isDark ? 0.14 : 0.12)),
            )
          : null,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (ctx) => _MobileShowcasePickerSheet(
        initialPicked: d.showcase,
        favorites: d.favorites,
      ),
    );
    if (res == null) return;
    final keys = [for (final t in res) '${t.source}:${t.id}'];
    final meta = <String, dynamic>{
      for (final t in res) '${t.source}:${t.id}': _pt(t).toJson(),
    };
    await setSetting(key: _showcaseKey, value: jsonEncode(keys));
    await setSetting(key: _showcaseMetaKey, value: jsonEncode(meta));
    if (appGradient.value.mode == 'pinned') {
      final firstArt = res.firstOrNull?.artwork;
      final valid = firstArt != null && firstArt.startsWith('https://');
      await saveAppGradient(appGradient.value.copyWith(art: valid ? firstArt : null, clearArt: !valid));
    }
    unawaited(syncNow());
    _reload();
  }

  Future<void> _editTheme() {
    if (isFlowSurfacePreset()) return Future<void>.value();
    return showModalBottomSheet<void>(
        context: context,
        showDragHandle: true,
        isScrollControlled: true,
        constraints: const BoxConstraints(maxWidth: 560),
        builder: (ctx) {
          final mq = MediaQuery.of(ctx);
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: (mq.size.height * .82).clamp(280.0, mq.size.height - mq.padding.top - 16)),
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                    child: Text(tr('Тема профиля и приложения'), style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
                  ),
                  SettingsGroup(title: tr('Акцентный цвет'), rows: const [AccentPicker()]),
                  SettingsGroup(title: tr('Градиентный фон'), rows: const [GradientPicker()]),
                ],
              ),
            ),
          );
        },
      );
  }

  void _playShowcase(_Own d, ProfileTrack t) {
    final i = d.showcase.indexWhere((x) => x.source == t.source && x.id == t.id);
    if (i >= 0 && d.showcase[i].url.isNotEmpty) {
      audio.playList(d.showcase, i);
    } else {
      playProfileTrack(t);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mqSize = MediaQuery.sizeOf(context);
    final isShort = mqSize.height < 460;
    void openSettings() => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const SettingsPage()));
    final d = _current;

    void shareOwn() => d.profile.handle.isEmpty
        ? _snack(tr('Задай ник в «Изменить» → «Имя и ник», чтобы делиться профилем'))
        : shareProfileLink(d.profile.handle, d.profile.name);

    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flowCanvasBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final flowInk = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final flowCtaFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    final flowPillBg = _scrolled
        ? flowCanvasBg.withValues(alpha: 0.94)
        : flowCanvasBg.withValues(alpha: isDark ? 0.56 : 0.78);
    final flowPillSide = BorderSide(
      color: flowInk.withValues(alpha: 0.16),
      width: 1,
    );

    final chipBg = isFlow
        ? flowPillBg
        : (_scrolled
            ? cs.surfaceContainerHighest.withValues(alpha: .96)
            : cs.surface.withValues(alpha: .78));
    final icoStyle = IconButton.styleFrom(
      backgroundColor: chipBg,
      foregroundColor: isFlow ? flowInk : cs.onSurface,
      side: isFlow ? flowPillSide : null,
      fixedSize: const Size.square(34),
      minimumSize: const Size.square(34),
      padding: EdgeInsets.zero,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      iconSize: 17,
    );
    final editPillStyle = FilledButton.styleFrom(
      backgroundColor: editing
          ? (isFlow ? flowInk : cs.primary)
          : chipBg,
      foregroundColor: editing
          ? (isFlow ? flowCtaFg : cs.onPrimary)
          : (isFlow ? flowInk : cs.onSurface),
      side: isFlow && !editing ? flowPillSide : null,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      minimumSize: const Size(0, 34),
      fixedSize: const Size.fromHeight(34),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.compact,
      textStyle: const TextStyle(fontFamily: 'Onest', fontSize: 12.2, fontWeight: FontWeight.w600),
    );
    final badgePillStyle = FilledButton.styleFrom(
      backgroundColor: chipBg,
      foregroundColor: isFlow ? flowInk : cs.onSurface,
      side: isFlow ? flowPillSide : null,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      minimumSize: const Size(0, 34),
      fixedSize: const Size.fromHeight(34),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.compact,
      textStyle: const TextStyle(fontFamily: 'Onest', fontSize: 12.2, fontWeight: FontWeight.w600),
    );
    final showEditLabel = mqSize.width >= 360;
    final showBadgeLabel = mqSize.width >= 380;

    return Stack(children: [
      NotificationListener<ScrollNotification>(
        onNotification: (n) {
          final s = n.metrics.axis == Axis.vertical && n.metrics.pixels > 24;
          if (s != _scrolled) setState(() => _scrolled = s);
          return false;
        },
        child: RefreshIndicator(
          onRefresh: () async {
            _reload();
            await (_inflight ?? Future<void>.value());
          },
          child: ProfileView(
            profile: d.profile,
            own: true,
            editing: editing,
            offline: d.offline,
            onRetry: _reload,
            statsLayout: statsLayout,
            onStatsLayout: (l) {
              setState(() => statsLayout = l);
              _safeCall(() => setSetting(key: 'stats_layout_v2', value: jsonEncode(l.toJson())))
                  .then((_) => publishProfile(d.profile, d.privacy));
            },
            playing: playing,
            statsCover: audio.current?.artwork ?? d.favorites.firstOrNull?.artwork,
            likesCount: d.favorites.length,
            onEdit: () => setState(() => editing = !editing),
            onEditName: _editName,
            onEditTheme: isFlow ? null : _editTheme,
            onOpenSettings: openSettings,
            onAvatarTap: editing ? () => changeAvatar(context) : null,
            onBannerTap: () => _editBanner(d),
            onEditBio: () => _editBio(d),
            onEditShowcase: () => _editShowcase(d),
            onPlayTrack: (t) => _playShowcase(d, t),
            onTrackMenu: (t) {
              final known = d.showcase.where((x) => x.source == t.source && x.id == t.id).firstOrNull;
              openProfileTrackMenu(context, t, knownTrack: known);
            },
            onStatsTap: () => topArtistsSheet(context),
            onOpenPlaylist: (p) => Navigator.of(context).push(MaterialPageRoute(builder: (_) => PlaylistPage(id: p.id))),
            onOpenFriends: () => showFriendsSheet(
              context,
              title: tr('Друзья'),
              people: d.profile.friends ?? const [],
              requests: d.requests,
            ).then((_) => _reload()),
            onOpenUser: (u) => openUserProfile(context, u.handle, initial: u),
            onOpenFollowers: () => showFriendsSheet(
              context,
              title: tr('Подписчики'),
              people: const [],
              requests: d.requests,
            ).then((_) => _reload()),
            onOpenFollowing: () => showSubscriptionsSheet(
              context,
              people: d.sent,
              artists: d.profile.followedArtists ?? const [],
              own: true,
              search: searchPeople,
              onOpenUser: (u) => openUserProfile(context, u.handle, initial: u),
              onOpenArtist: (a) => Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) => ArtistPage(name: a.name, source: normalizeArtistSource(a.source)),
                ),
              ),
              onCancelFollowing: (u) async {
                await Api.instance.removeFriend(u.handle);
                invalidateProfileCache();
                profileVersion.value++;
              },
              onToggleArtistFollow: (a, follow) => toggleArtistFollowWithServer(
                source: normalizeArtistSource(a.source),
                name: a.name,
                avatar: a.avatar,
                follow: follow,
              ),
            ).then((_) => _reload()),
            onOpenArtist: (a) => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => ArtistPage(name: a.name, source: normalizeArtistSource(a.source))),
            ),
            onPostComment: (text) => d.profile.handle.isEmpty
                ? _snack(tr('Войди в аккаунт, чтобы оставлять комментарии'))
                : postProfileComment(context, d.profile.handle, text).then((_) => _reload()),
            onDeleteComment: (c) => deleteProfileComment(context, c).then((ok) {
              if (ok) _reload();
            }),
            onToggleCommentLike: (c, liked) => toggleCommentLike(context, c, liked),
            onAllComments: d.profile.handle.isEmpty ? null : () => showAllComments(context, d.profile.handle, onChanged: _reload),
            blockOrder: order,
            onReorder: (o, {done = false}) {
              setState(() => order = o);
              if (done) {
                _safeCall(() => setSetting(key: 'profile_order', value: jsonEncode(o)))
                    .then((_) => publishProfile(d.profile, d.privacy));
              }
            },
            onShare: shareOwn,
          ),
        ),
      ),
      // Top-right over the banner in portrait:
      // View mode: compact monochrome [⋯] + [⚙] (Share & Edit live inside the `⋯` sheet).
      // Edit mode: 1-tap [✓ Готово] + [Имя и ник] (+ [Тема] in non-Flow only) + [⚙].
      if (!isShort)
        Positioned(
          top: 8,
          right: mqSize.width >= 640 ? (mqSize.width - 640) / 2 + 8 : 8,
          child: ClampedTextScale.chrome(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!editing)
                  IconButton.filledTonal(
                    key: const ValueKey('profile_more_btn'),
                    style: icoStyle,
                    tooltip: tr('Ещё'),
                    icon: const Icon(Icons.more_horiz_rounded),
                    onPressed: () => showProfileMoreSheet(
                      context,
                      onShare: shareOwn,
                      onEdit: () {
                        if (mounted) setState(() => editing = true);
                      },
                    ),
                  )
                else ...[
                  if (showEditLabel)
                    FilledButton.tonalIcon(
                      style: editPillStyle,
                      onPressed: () => setState(() => editing = false),
                      icon: const Icon(Icons.check_rounded, size: 16),
                      label: Text(
                        tr('Готово'),
                        maxLines: 1,
                      ),
                    )
                  else
                    IconButton.filledTonal(
                      style: icoStyle.copyWith(
                        backgroundColor: WidgetStatePropertyAll(isFlow ? flowInk : cs.primary),
                        foregroundColor: WidgetStatePropertyAll(isFlow ? flowCtaFg : cs.onPrimary),
                        side: const WidgetStatePropertyAll(BorderSide.none),
                      ),
                      tooltip: tr('Готово'),
                      onPressed: () => setState(() => editing = false),
                      icon: const Icon(Icons.check_rounded),
                    ),
                  const SizedBox(width: 6),
                  if (showBadgeLabel)
                    FilledButton.tonalIcon(
                      style: badgePillStyle,
                      onPressed: _editName,
                      icon: const Icon(Icons.badge_rounded, size: 17),
                      label: Text(tr('Имя и ник'), maxLines: 1),
                    )
                  else
                    IconButton.filledTonal(
                      style: icoStyle,
                      tooltip: tr('Имя и ник'),
                      onPressed: _editName,
                      icon: const Icon(Icons.badge_rounded),
                    ),
                  if (!isFlow) ...[
                    const SizedBox(width: 6),
                    if (mqSize.width >= 430)
                      FilledButton.tonalIcon(
                        style: badgePillStyle,
                        onPressed: _editTheme,
                        icon: const Icon(Icons.palette_rounded, size: 17),
                        label: Text(tr('Тема'), maxLines: 1),
                      )
                    else
                      IconButton.filledTonal(
                        style: icoStyle,
                        tooltip: tr('Тема'),
                        onPressed: _editTheme,
                        icon: const Icon(Icons.palette_rounded),
                      ),
                  ],
                ],
                const SizedBox(width: 6),
                IconButton.filledTonal(
                  style: icoStyle,
                  tooltip: tr('Настройки'),
                  icon: const Icon(Icons.settings_rounded),
                  onPressed: openSettings,
                ),
              ],
            ),
          ),
        ),
    ]);
  }
}

/// «Посмотреть, как видят другие»: the own profile through the privacy filter.
class _EditProfileNameDialog extends StatefulWidget {
  const _EditProfileNameDialog({
    required this.initialName,
    required this.initialUser,
  });

  final String initialName;
  final String initialUser;

  @override
  State<_EditProfileNameDialog> createState() => _EditProfileNameDialogState();
}

class _EditProfileNameDialogState extends State<_EditProfileNameDialog> {
  late final TextEditingController _name = TextEditingController(text: widget.initialName);
  late final TextEditingController _user = TextEditingController(text: widget.initialUser);

  @override
  void dispose() {
    _name.dispose();
    _user.dispose();
    super.dispose();
  }

  InputDecoration _deco(String label) =>
      InputDecoration(labelText: label, border: OutlineInputBorder(borderRadius: BorderRadius.circular(20)));

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      title: Text(tr('Имя и ник')),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          TextField(controller: _name, decoration: _deco(tr('Имя'))),
          const SizedBox(height: 12),
          TextField(
            controller: _user,
            decoration: _deco(tr('Имя пользователя')).copyWith(
              suffixIcon: CountryFlagSuffixButton(controller: _user),
            ),
          ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Отмена'))),
        FilledButton(
          onPressed: () => Navigator.pop(context, (_name.text.trim(), _user.text.trim())),
          child: Text(tr('Сохранить')),
        ),
      ],
    );
  }
}

class _EditProfileBioDialog extends StatefulWidget {
  const _EditProfileBioDialog({required this.initialBio});

  final String initialBio;

  @override
  State<_EditProfileBioDialog> createState() => _EditProfileBioDialogState();
}

class _EditProfileBioDialogState extends State<_EditProfileBioDialog> {
  late final TextEditingController _bio = TextEditingController(text: widget.initialBio);

  @override
  void dispose() {
    _bio.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      title: Text(tr('О себе')),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: TextField(
          controller: _bio,
          autofocus: true,
          decoration: InputDecoration(
            labelText: tr('Пара слов о себе и своей музыке'),
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(20)),
          ),
          minLines: 2,
          maxLines: 5,
          maxLength: 300,
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Отмена'))),
        FilledButton(
          onPressed: () => Navigator.pop(context, _bio.text.trim()),
          child: Text(tr('Сохранить')),
        ),
      ],
    );
  }
}

class _PreviewPage extends StatefulWidget {
  const _PreviewPage();
  @override
  State<_PreviewPage> createState() => _PreviewPageState();
}

class _PreviewPageState extends State<_PreviewPage> {
  late final Future<_Own> data = _loadOwn(network: false);
  bool friend = false;

  @override
  Widget build(BuildContext context) => FutureBuilder<_Own>(
        future: data,
        builder: (context, snap) {
          final d = snap.data ?? _memOwnCache ?? _synthesizeFallbackOwn(Api.instance.account.value);
          final seen = asSeenBy(d.profile, d.privacy, isFriend: friend);
          return VisitorProfileThemeScope(
            visitorTheme: seen.theme,
            pinnedShowcaseArt: seen.showcase?.firstOrNull?.artwork,
            builder: (themedCtx, hasGradient) {
              final solidSurface = Theme.of(themedCtx).colorScheme.surface.withValues(alpha: 1.0);
              return Scaffold(
                backgroundColor: hasGradient ? Colors.transparent : solidSurface,
                extendBodyBehindAppBar: true,
                appBar: AppBar(
                  backgroundColor: Colors.transparent,
                  title: PillSwitch(
                    dense: true,
                    items: [(null, tr('Остальные')), (null, tr('Друзья'))],
                    selected: friend ? 1 : 0,
                    onChanged: (i) => setState(() => friend = i == 1),
                  ),
                ),
                body: ProfileView(profile: seen, own: false),
              );
            },
          );
        },
      );
}

class _Own {
  _Own(
    this.profile,
    this.privacy,
    this.showcase,
    this.favorites, [
    this.requests = const [],
    this.serverOrder = const [],
    this.sent = const [],
    this.offline = false,
  ]);

  /// My friend requests nobody answered yet («Подписки»).
  final List<ProfileUser> sent;
  /// The block layout saved on the server (a new phone starts from it).
  final List<String> serverOrder;
  /// Incoming friend requests.
  final List<ProfileUser> requests;
  final Profile profile;
  final ProfilePrivacy privacy;
  final List<Track> showcase;
  final List<Track> favorites;
  final bool offline;

  _Own withOffline(bool v) => _Own(profile, privacy, showcase, favorites, requests, serverOrder, sent, v);
}

class _MobileShowcasePickerSheet extends StatefulWidget {
  const _MobileShowcasePickerSheet({
    required this.initialPicked,
    required this.favorites,
  });

  final List<Track> initialPicked;
  final List<Track> favorites;

  @override
  State<_MobileShowcasePickerSheet> createState() => _MobileShowcasePickerSheetState();
}

class _MobileShowcasePickerSheetState extends State<_MobileShowcasePickerSheet> {
  final TextEditingController _searchCtrl = TextEditingController();
  late final List<Track> _picked = List.of(widget.initialPicked);
  late int _tab = widget.favorites.isEmpty ? 1 : 0; // 0 = Любимое, 1 = Глобальный поиск
  String _query = '';
  Timer? _debounce;
  int _searchSeq = 0;
  bool _searching = false;
  List<Track> _globalResults = const [];
  String _lastGlobalQuery = '';

  @override
  void dispose() {
    _debounce?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _switchTab(int next) {
    if (_tab == next) return;
    setState(() => _tab = next);
    if (next == 1) {
      final q = _query.trim();
      if (q.length >= 2 && q != _lastGlobalQuery) {
        _scheduleGlobalSearch(q, immediate: true);
      }
    }
  }

  void _onQueryChanged(String raw) {
    setState(() => _query = raw);
    if (_tab == 1) {
      _scheduleGlobalSearch(raw);
    }
  }

  void _scheduleGlobalSearch(String raw, {bool immediate = false}) {
    _debounce?.cancel();
    final q = raw.trim();
    if (q.length < 2) {
      _searchSeq++;
      setState(() {
        _searching = false;
        _globalResults = const [];
        _lastGlobalQuery = '';
      });
      return;
    }
    setState(() => _searching = true);
    Future<void> run() async {
      final seq = ++_searchSeq;
      final res = await Future.wait<List<Track>>([
        searchIn(query: q, source: 'soundcloud').catchError((_) => <Track>[]),
        searchIn(query: q, source: 'youtube').catchError((_) => <Track>[]),
      ]);
      if (!mounted || seq != _searchSeq) return;
      final sc = res[0];
      final yt = res[1];
      final merged = <Track>[];
      final seen = <String>{};
      final maxLen = math.max(sc.length, yt.length);
      for (var i = 0; i < maxLen; i++) {
        if (i < sc.length) {
          final t = sc[i];
          if (seen.add('${t.source}:${t.id}')) merged.add(t);
        }
        if (i < yt.length) {
          final t = yt[i];
          if (seen.add('${t.source}:${t.id}')) merged.add(t);
        }
      }
      setState(() {
        _searching = false;
        _globalResults = merged;
        _lastGlobalQuery = q;
      });
    }

    if (immediate) {
      unawaited(run());
    } else {
      _debounce = Timer(const Duration(milliseconds: 320), () {
        unawaited(run());
      });
    }
  }

  void _toggle(Track t) {
    final k = '${t.source}:${t.id}';
    final idx = _picked.indexWhere((x) => '${x.source}:${x.id}' == k);
    setState(() {
      if (idx >= 0) {
        _picked.removeAt(idx);
      } else if (_picked.length < _showcaseMax) {
        _picked.add(t);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mq = MediaQuery.of(context);
    final isGlobal = _tab == 1;
    final qTrim = _query.trim();
    final qLower = qTrim.toLowerCase();
    final visible = isGlobal
        ? _globalResults
        : (qLower.isEmpty
            ? widget.favorites
            : [
                for (final t in widget.favorites)
                  if ('${t.title} ${t.artist}'.toLowerCase().contains(qLower)) t,
              ]);

    final keyboard = mq.viewInsets.bottom;
    final sheetH = (mq.size.height * (mq.size.height < 500 ? .88 : .80))
        .clamp(280.0, mq.size.height - mq.padding.top - 24);

    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(bottom: keyboard),
        child: SizedBox(
          height: math.min(sheetH, math.max(260.0, mq.size.height - keyboard - mq.padding.top - 24)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        tr('Витрина'),
                        style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                      decoration: ShapeDecoration(
                        color: cs.secondaryContainer,
                        shape: const StadiumBorder(),
                      ),
                      child: Text(
                        '${_picked.length} / $_showcaseMax',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                          color: cs.onSecondaryContainer,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 10),
                child: Text(
                  tr('До {n} треков. Первый трек становится главной карточкой витрины.')
                      .replaceAll('{n}', '$_showcaseMax'),
                  style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                ),
              ),
              if (_picked.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (var i = 0; i < _picked.length; i++) ...[
                          if (i > 0) const SizedBox(width: 6),
                          InputChip(
                            avatar: CircleAvatar(
                              backgroundColor: cs.primary,
                              foregroundColor: cs.onPrimary,
                              child: Text(
                                '${i + 1}',
                                style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w800),
                              ),
                            ),
                            label: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 140),
                              child: Text(
                                _picked[i].title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            onDeleted: () => setState(() => _picked.removeAt(i)),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: PillSwitch(
                  dense: true,
                  items: [
                    (null, tr('Любимое')),
                    (null, tr('Глобальный поиск')),
                  ],
                  selected: _tab,
                  onChanged: _switchTab,
                ),
              ),
              const SizedBox(height: 10),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: TextField(
                  controller: _searchCtrl,
                  onChanged: _onQueryChanged,
                  textInputAction: TextInputAction.search,
                  decoration: InputDecoration(
                    hintText: isGlobal
                        ? tr('Найти любой трек (SoundCloud, YouTube)…')
                        : tr('Найти в любимом…'),
                    prefixIcon: const Icon(Icons.search_rounded, size: 20),
                    suffixIcon: _query.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.close_rounded, size: 18),
                            onPressed: () {
                              _searchCtrl.clear();
                              _onQueryChanged('');
                            },
                          )
                        : null,
                    filled: true,
                    fillColor: cs.surfaceContainerHigh,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(999),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 8),
              Expanded(
                child: isGlobal && _searching
                    ? const Center(child: PolyLiquidLoader())
                    : visible.isEmpty
                        ? Center(
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 24),
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    isGlobal
                                        ? (qTrim.length < 2
                                            ? tr('Введите название трека или исполнителя')
                                            : tr('Ничего не найдено'))
                                        : (widget.favorites.isEmpty
                                            ? tr('В любимом пока пусто — попробуйте глобальный поиск')
                                            : tr('Ничего не найдено')),
                                    textAlign: TextAlign.center,
                                    style: TextStyle(color: cs.onSurfaceVariant),
                                  ),
                                  if (!isGlobal && widget.favorites.isEmpty) ...[
                                    const SizedBox(height: 12),
                                    FilledButton.tonal(
                                      onPressed: () => _switchTab(1),
                                      child: Text(tr('Глобальный поиск')),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          )
                        : ListView.builder(
                            itemCount: visible.length,
                            itemBuilder: (_, idx) {
                              final t = visible[idx];
                              final k = '${t.source}:${t.id}';
                              final pickIdx = _picked.indexWhere((x) => '${x.source}:${x.id}' == k);
                              final picked = pickIdx >= 0;
                              final sub = isGlobal
                                  ? '${t.artist} · ${artistSourceDisplayLabel(t.source)}'
                                  : t.artist;
                              return ListTile(
                                tileColor: picked
                                    ? cs.primaryContainer.withValues(alpha: 0.28)
                                    : Colors.transparent,
                                leading: ClipRRect(
                                  borderRadius: BorderRadius.circular(10),
                                  child: SizedBox(
                                    width: 44,
                                    height: 44,
                                    child: (t.artwork != null && t.artwork!.isNotEmpty)
                                        ? artImage(t.artwork!, size: 44)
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
                                title: Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                                subtitle: Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis),
                                trailing: CircleAvatar(
                                  radius: 14,
                                  backgroundColor: picked ? cs.primary : cs.surfaceContainerHigh,
                                  foregroundColor: cs.onPrimary,
                                  child: picked
                                      ? Text(
                                          '${pickIdx + 1}',
                                          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w800),
                                        )
                                      : null,
                                ),
                                onTap: () => _toggle(t),
                              );
                            },
                          ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
                child: FilledButton(
                  onPressed: () => Navigator.pop(context, _picked),
                  child: Text(tr('Готово')),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
