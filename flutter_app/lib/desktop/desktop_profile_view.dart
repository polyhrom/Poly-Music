// Desktop Profile view («Профиль» & `/u/<handle>`) matching `server/src/desktop/views.js` `V.profile` / `V.u`.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../api.dart';
import '../app_gradient.dart' show appGradient, saveAppGradient;
import '../art.dart';
import '../artist_avatars.dart' show lookupArtistAvatar;
import '../avatar.dart' show BetaBadge;
import '../confirm_dialog.dart';
import '../country_flag_picker.dart';
import '../crop_page.dart';
import '../history.dart' show WeekData, historyVersion, listenHistory, weekSummary;
import '../i18n.dart';
import '../library_page.dart'
    show
        favTileCoverWidget,
        newPlaylistDialog,
        playlistCoverWidget,
        playlistsVersion,
        tracksWord;
import '../listen_buckets.dart' show listenBuckets;
import '../main.dart' show audio;
import '../optimistic.dart' show optimisticChanges, withOptimistic;
import '../player_extras.dart' show favoritesVersion;
import '../silk_wave.dart' show PolySilkWave;
import '../profile_model.dart';
import '../profile_page.dart' show loadPrivacy, profileVersion;
import '../profile_view.dart' show relTime;
import '../settings_page.dart' show tick;
import '../smart_wave.dart' show toggleTrackFavoriteWithWave;
import '../social.dart'
    show
        Friends,
        VisitorProfileThemeScope,
        deleteProfileComment,
        invalidateProfileCache,
        loadFriends,
        openProfileTrackMenu,
        parseProfileUser,
        postProfileComment,
        profileFromServer,
        profileLink,
        publishProfile,
        searchPeople,
        toggleCommentLike;
import '../src/rust/api/core.dart';
import '../src/rust/api/library.dart';
import '../sync.dart' show cacheLocalAccountMeta, loadCachedAccountMeta, syncNow;
import '../theme.dart' show resolveAccentColor, themeAccent;
import '../tile_order.dart' show TileOrder, favTileId;
import '../together.dart' show Together, joinRoom;
import '../ws_client.dart' show WsClient;
import 'desktop_dialogs.dart' show desktopSolidDialogTheme;
import 'desktop_motion.dart'
    show DesktopCascadeItem, DesktopSegGlider, DesktopSmoothEllipticalGlow;
import 'desktop_theme_tokens.dart'
    show DesktopNavController, DesktopNavTab, DesktopTokens;

const int showcaseMax = 5;
const _bioKey = 'profile_bio_v1';
const _showcaseKey = 'profile_showcase_v1';
const _showcaseMetaKey = 'profile_showcase_meta_v1';
const _bannerKey = 'profile_banner_v1';
const _bannerRemoved = 'removed';
const _cachedOwnProfileKey = 'cached_own_profile_v1';

class _ProfileGlassScope extends InheritedWidget {
  const _ProfileGlassScope({required this.glass, required super.child});

  final bool? glass;

  static bool isGlassOf(BuildContext context) {
    final scoped =
        context.dependOnInheritedWidgetOfExactType<_ProfileGlassScope>()?.glass;
    return scoped ?? DesktopTokens.isGlass();
  }

  static Color cardSurface(BuildContext context) =>
      DesktopTokens.cardSurface(context, glass: isGlassOf(context));

  static Color elevatedSurface(BuildContext context) =>
      DesktopTokens.elevatedSurface(context, glass: isGlassOf(context));

  static Border? panelBorder(BuildContext context) =>
      DesktopTokens.panelBorder(context, glass: isGlassOf(context));

  @override
  bool updateShouldNotify(_ProfileGlassScope oldWidget) =>
      glass != oldWidget.glass;
}

class _ProfileBundle {
  const _ProfileBundle({
    required this.profile,
    required this.isOwn,
    this.privacy = const ProfilePrivacy(),
    this.showcaseTracks = const [],
    this.favorites = const [],
    this.playlists = const [],
    this.orderedTileIds = const [],
    this.incomingRequests = const [],
    this.outgoingRequests = const [],
    this.visitorFollowers = const [],
    this.visitorFollowing = const [],
    this.weekData,
    this.dayParts,
    this.offline = false,
  });

  final Profile profile;
  final bool isOwn;
  final ProfilePrivacy privacy;
  final List<Track> showcaseTracks;
  final List<Track> favorites;
  final List<PlaylistInfo> playlists;
  final List<String> orderedTileIds;
  final List<ProfileUser> incomingRequests;
  final List<ProfileUser> outgoingRequests;
  final List<ProfileUser> visitorFollowers;
  final List<ProfileUser> visitorFollowing;
  final WeekData? weekData;
  final List<double>? dayParts;
  final bool offline;

  _ProfileBundle copyWith({
    Profile? profile,
    bool? isOwn,
    ProfilePrivacy? privacy,
    List<Track>? showcaseTracks,
    List<Track>? favorites,
    List<PlaylistInfo>? playlists,
    List<String>? orderedTileIds,
    List<ProfileUser>? incomingRequests,
    List<ProfileUser>? outgoingRequests,
    List<ProfileUser>? visitorFollowers,
    List<ProfileUser>? visitorFollowing,
    WeekData? weekData,
    List<double>? dayParts,
    bool? offline,
  }) {
    return _ProfileBundle(
      profile: profile ?? this.profile,
      isOwn: isOwn ?? this.isOwn,
      privacy: privacy ?? this.privacy,
      showcaseTracks: showcaseTracks ?? this.showcaseTracks,
      favorites: favorites ?? this.favorites,
      playlists: playlists ?? this.playlists,
      orderedTileIds: orderedTileIds ?? this.orderedTileIds,
      incomingRequests: incomingRequests ?? this.incomingRequests,
      outgoingRequests: outgoingRequests ?? this.outgoingRequests,
      visitorFollowers: visitorFollowers ?? this.visitorFollowers,
      visitorFollowing: visitorFollowing ?? this.visitorFollowing,
      weekData: weekData ?? this.weekData,
      dayParts: dayParts ?? this.dayParts,
      offline: offline ?? this.offline,
    );
  }
}

class DesktopProfileView extends StatefulWidget {
  const DesktopProfileView({
    super.key,
    required this.nav,
    this.handle,
  });

  final DesktopNavController nav;
  final String? handle;

  @override
  State<DesktopProfileView> createState() => _DesktopProfileViewState();
}

class _DesktopProfileViewState extends State<DesktopProfileView> {
  static _ProfileBundle? _memOwn;
  static int? _memOwnId;
  static final Map<String, _ProfileBundle> _memVisitor = {};
  static final Map<String, String?> _artistAvatars = {};

  _ProfileBundle? _bundle;
  bool _loading = true;
  String? _error;
  bool _busyFriend = false;
  bool _busyRoom = false;
  bool _postingComment = false;
  bool _loadingMoreComments = false;
  String? _friendRoomCode;
  String? _wsProfileTopic;
  int _loadSeq = 0;

  Set<String> _likedKeys = const {};
  String? _playingKey;
  bool _isPlaying = false;
  List<ProfileComment> _extraComments = const [];

  final TextEditingController _commentCtrl = TextEditingController();
  final FocusNode _commentFocus = FocusNode();
  StreamSubscription<MediaItem?>? _mediaSub;
  StreamSubscription<bool>? _playingSub;

  bool get _inTest =>
      WidgetsBinding.instance.runtimeType.toString().contains('Test');

  bool get _isOwnRoute =>
      widget.handle == null || widget.handle!.trim().isEmpty;

  String get _cleanHandle {
    var h = (widget.handle ?? '').trim();
    if (h.startsWith('@')) h = h.substring(1);
    return h;
  }

  Future<T?> _safeCall<T>(FutureOr<T?> Function() fn) async {
    try {
      return await fn();
    } catch (_) {
      return null;
    }
  }

  void _syncAudioState() {
    try {
      final cur = audio.current;
      _playingKey = cur == null ? null : '${cur.source}:${cur.id}';
      _isPlaying = audio.player.playing;
    } catch (_) {
      _playingKey = null;
      _isPlaying = false;
    }
  }

  void _hookAudio() {
    try {
      _mediaSub = audio.mediaItem.listen((_) {
        if (!mounted) return;
        setState(_syncAudioState);
      });
      _playingSub = audio.player.playingStream.listen((_) {
        if (!mounted) return;
        setState(_syncAudioState);
      });
    } catch (_) {
      // Headless widget tests without initialized audio handler.
    }
  }

  void _syncWsTopic(int id) {
    final next = id > 0 ? 'profile:$id' : null;
    if (next == _wsProfileTopic) return;
    try {
      if (_wsProfileTopic != null) {
        WsClient.instance.unsubscribeTopic(_wsProfileTopic!);
      }
      _wsProfileTopic = next;
      if (next != null && !_inTest) {
        WsClient.instance.subscribeTopic(next);
      }
    } catch (_) {
      _wsProfileTopic = next;
    }
  }

  void _onWsCommentsChanged() {
    if (!mounted) return;
    final ev = WsClient.instance.lastCommentEvent.value;
    final myPid = _bundle?.profile.id ?? 0;
    if (ev != null &&
        ev['profile_id'] is num &&
        myPid > 0 &&
        (ev['profile_id'] as num).toInt() != myPid) {
      return;
    }
    unawaited(_loadProfile(refresh: true, silent: true));
  }

  void _onLocalDataChanged() {
    if (!mounted) return;
    if (_bundle?.isOwn == true || _isOwnRoute) {
      unawaited(_loadProfile(refresh: true, silent: true));
    } else {
      unawaited(_loadLikes());
    }
  }

  void _onProfileVersionChanged() {
    if (!mounted) return;
    unawaited(_loadProfile(refresh: true, silent: true));
  }

  @override
  void initState() {
    super.initState();
    _syncAudioState();
    _hookAudio();
    Api.instance.account.addListener(_onLocalDataChanged);
    profileVersion.addListener(_onProfileVersionChanged);
    favoritesVersion.addListener(_onLocalDataChanged);
    playlistsVersion.addListener(_onLocalDataChanged);
    historyVersion.addListener(_onLocalDataChanged);
    WsClient.instance.commentsVersion.addListener(_onWsCommentsChanged);

    _primeFromMemory();
    unawaited(_loadLikes());
    unawaited(_loadProfile(refresh: true));
  }

  @override
  void didUpdateWidget(covariant DesktopProfileView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.handle != widget.handle) {
      _commentCtrl.clear();
      _friendRoomCode = null;
      _error = null;
      _extraComments = const [];
      _syncWsTopic(0);
      _primeFromMemory();
      unawaited(_loadProfile(refresh: true));
    }
  }

  @override
  void dispose() {
    Api.instance.account.removeListener(_onLocalDataChanged);
    profileVersion.removeListener(_onProfileVersionChanged);
    favoritesVersion.removeListener(_onLocalDataChanged);
    playlistsVersion.removeListener(_onLocalDataChanged);
    historyVersion.removeListener(_onLocalDataChanged);
    WsClient.instance.commentsVersion.removeListener(_onWsCommentsChanged);
    _mediaSub?.cancel();
    _playingSub?.cancel();
    _commentCtrl.dispose();
    _commentFocus.dispose();
    _syncWsTopic(0);
    super.dispose();
  }

  void _primeFromMemory() {
    if (_isOwnRoute) {
      final acc = Api.instance.account.value;
      final accId = acc?.id ?? 0;
      if (_memOwn != null && _memOwnId == accId) {
        _bundle = _memOwn;
        _loading = false;
      } else {
        _bundle = _synthesizeFallbackOwn(acc);
        _loading = false;
      }
      _syncWsTopic(_bundle?.profile.id ?? 0);
    } else {
      final cached = _memVisitor[_cleanHandle.toLowerCase()];
      _bundle = cached;
      _loading = cached == null;
      _syncWsTopic(cached?.profile.id ?? 0);
    }
  }

  _ProfileBundle _synthesizeFallbackOwn(Account? rawAcc) {
    final acc = rawAcc ?? Account(const {'id': 0});
    final hasIdentity =
        (acc.username != null && acc.username!.isNotEmpty) || acc.id > 0;
    final p = Profile(
      id: acc.id,
      name: acc.title,
      username: acc.username,
      avatarUrl: acc.avatarUrl,
      bannerUrl: acc.bannerUrl,
      tester: acc.tester,
      bio: null,
      activity: const ProfileActivity(kind: ActivityKind.online),
      friendsCount: 0,
      followersCount: 0,
      followingCount: 0,
      showcase: const [],
      stats: const ProfileStats(hours: 0, plays: 0),
      playlists: const [],
      friends: const [],
      comments: const [],
      commentsTotal: 0,
      canComment: hasIdentity,
      joinedAt: acc.createdAt,
      followedArtists: const [],
    );
    return _ProfileBundle(
      profile: p,
      isOwn: true,
      orderedTileIds: const [favTileId],
    );
  }

  Future<void> _loadLikes() async {
    final favs = await _safeCall(() => favorites()) ?? const <Track>[];
    if (!mounted) return;
    setState(() {
      _likedKeys = {for (final t in favs) '${t.source}:${t.id}'};
    });
  }

  Future<void> _loadProfile({bool refresh = false, bool silent = false}) async {
    final seq = ++_loadSeq;
    if (_isOwnRoute) {
      await _loadOwn(seq, refresh: refresh);
      return;
    }
    final handle = _cleanHandle;
    final me = Api.instance.account.value;
    final isSameAsMe = me != null &&
        ((me.username != null &&
                me.username!.isNotEmpty &&
                me.username!.toLowerCase() == handle.toLowerCase()) ||
            (me.id > 0 && handle == 'id:${me.id}'));
    if (isSameAsMe) {
      await _loadOwn(seq, refresh: refresh);
      return;
    }
    await _loadVisitor(seq, handle, refresh: refresh, silent: silent);
  }

  Future<void> _loadOwn(int seq, {bool refresh = true}) async {
    var acc = Api.instance.account.value;
    if ((acc == null ||
            (acc.id <= 0 && (acc.username == null || acc.username!.isEmpty))) &&
        Api.instance.signedIn) {
      final cachedAcc = await _safeCall(() => loadCachedAccountMeta());
      if (cachedAcc != null) acc = cachedAcc;
    }
    acc ??= Account(const {'id': 0});
    if (acc.id > 0 || (acc.username != null && acc.username!.isNotEmpty)) {
      unawaited(cacheLocalAccountMeta(acc));
    }

    final stF = _safeCall(() => stats());
    final topF = _safeCall(() => topArtists(limit: 8));
    final plsF = _safeCall(() => playlists());
    final favsF = _safeCall(() => favorites());
    final flwF = _safeCall(() => followed());
    final histF = _safeCall(() => listenHistory());
    final weekF = _safeCall(() => weekSummary());
    final bucketsF = _safeCall(() => listenBuckets());
    final bioF = _safeCall(() => getSetting(key: _bioKey));
    final bannerF = _safeCall(() => getSetting(key: _bannerKey));
    final privacyF = _safeCall(() => loadPrivacy());
    final pinnedF = _safeCall(() => getSetting(key: _showcaseKey));
    final showcaseMetaF = _safeCall(() => getSetting(key: _showcaseMetaKey));
    final cachedOwnRawF = _safeCall(() => getSetting(key: _cachedOwnProfileKey));
    if (!_inTest) {
      await _safeCall(() => TileOrder.instance.load());
    }

    final myHandle = (acc.username != null && acc.username!.isNotEmpty)
        ? acc.username!
        : (acc.id > 0 ? 'id:${acc.id}' : null);

    var networkFailed = false;
    Friends? fr;
    Map<String, dynamic>? srv;

    if (Api.instance.signedIn) {
      try {
        fr = await loadFriends(fallbackToCache: true);
      } catch (_) {
        networkFailed = true;
        fr = await _safeCall(() => loadFriends(cachedOnly: true));
      }
      if (myHandle != null) {
        try {
          srv = await Api.instance.user(
            myHandle,
            refresh: refresh,
            fallbackToCache: true,
          );
        } catch (_) {
          networkFailed = true;
          srv = await _safeCall(() => Api.instance.cachedUser(myHandle));
        }
      }
    }

    if (!mounted || seq != _loadSeq) return;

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
    final rawPls = await plsF ?? const <PlaylistInfo>[];
    final pls = List<PlaylistInfo>.of(rawPls);
    if (!_inTest) {
      final plOrder = {
        for (var i = 0; i < TileOrder.instance.order.length; i++)
          TileOrder.instance.order[i]: i,
      };
      pls.sort(
        (a, b) => (plOrder[a.id] ?? 9999).compareTo(plOrder[b.id] ?? 9999),
      );
    }
    final favs = await favsF ?? const <Track>[];
    final flw = await flwF ?? const <FollowedArtist>[];
    final hist = await histF ?? const <(Track, DateTime)>[];
    final wk = await weekF;
    final (bucketWeek, bucketParts) = await bucketsF ?? (null, null);
    final bio = await bioF;
    final banner = await bannerF;
    final privacy = (await privacyF) ?? const ProfilePrivacy();

    List<String> pinned;
    try {
      pinned = (jsonDecode(await pinnedF ?? '') as List)
          .whereType<String>()
          .toList();
    } catch (_) {
      pinned = const [];
    }

    Profile? srvP;
    if (srv != null) {
      try {
        srvP = profileFromServer(srv);
      } catch (_) {}
    }

    // Resolve showcase tracks from favorites & history first, then fall back to
    // persisted showcase metadata (`profile_showcase_meta_v1`) and cached/server
    // showcase entries (for tracks pinned from global search or another device).
    final lookup = <String, Track>{};
    for (final (ht, _) in hist) {
      lookup.putIfAbsent('${ht.source}:${ht.id}', () => ht);
    }
    for (final t in favs) {
      lookup['${t.source}:${t.id}'] = t;
    }
    final persistedMeta = _parseShowcaseMeta(await showcaseMetaF);
    final metaLookup = <String, ProfileTrack>{};
    for (final pt in cachedOwnP?.showcase ?? const <ProfileTrack>[]) {
      metaLookup['${pt.source}:${pt.id}'] = pt;
    }
    for (final pt in srvP?.showcase ?? const <ProfileTrack>[]) {
      metaLookup['${pt.source}:${pt.id}'] = pt;
    }
    metaLookup.addAll(persistedMeta);

    final showcaseTracks = <Track>[];
    var metaNeedsPersist = false;
    for (final k in pinned) {
      if (showcaseTracks.length >= showcaseMax) break;
      final localTrack = lookup[k];
      if (localTrack != null) {
        showcaseTracks.add(localTrack);
        continue;
      }
      final fallbackPt = metaLookup[k];
      if (fallbackPt != null) {
        final hydrated = await _hydrateTrackFromProfileTrack(fallbackPt);
        showcaseTracks.add(hydrated);
        if (!persistedMeta.containsKey(k)) {
          metaNeedsPersist = true;
        }
      }
    }
    if (metaNeedsPersist && showcaseTracks.isNotEmpty) {
      final mergedMeta = <String, dynamic>{
        for (final t in showcaseTracks)
          '${t.source}:${t.id}': _toProfileTrack(t).toJson(),
      };
      unawaited(
        _safeCall(
          () => setSetting(key: _showcaseMetaKey, value: jsonEncode(mergedMeta)),
        ),
      );
    }
    if (!mounted || seq != _loadSeq) return;

    // Compute dayParts from listenBuckets or history timestamps.
    var dayParts = bucketParts;
    if (dayParts == null && hist.isNotEmpty) {
      final counts = [0.0, 0.0, 0.0, 0.0];
      for (final (_, at) in hist) {
        counts[at.hour ~/ 6] += 1.0;
      }
      final sum = counts.fold<double>(0, (a, b) => a + b);
      if (sum > 0) {
        dayParts = [for (final c in counts) c / sum];
      }
    }

    final localBannerOk = !kIsWeb &&
        banner != null &&
        banner.isNotEmpty &&
        banner != _bannerRemoved &&
        banner.contains('/banner_') &&
        File(banner).existsSync();
    final serverBanner = acc.bannerUrl ?? srvP?.bannerUrl ?? cachedOwnP?.bannerUrl;
    final bannerUrl = banner == _bannerRemoved
        ? null
        : localBannerOk
            ? Uri.file(banner).toString()
            : serverBanner;

    final arrangedIds = _inTest
        ? <String>[favTileId, for (final p in pls) p.id]
        : TileOrder.instance.arrange({
            favTileId: favs.length,
            for (final p in pls) p.id: p.tracks.length,
          });

    final localPlaylists = [
      for (final p in pls)
        ProfilePlaylist(
          id: p.id,
          name: p.name,
          trackCount: p.tracks.length,
          artworks: switch (_inTest ? null : TileOrder.instance.playlistCover(p.id)) {
            final custom? when custom.startsWith('/') => ['$apiBase$custom'],
            final custom? => [custom],
            null => [
                for (final t in p.tracks)
                  if (t.artwork != null && t.artwork!.isNotEmpty) t.artwork!,
              ].take(4).toList(),
          },
        ),
    ];

    final g = appGradient.value;
    final accId = themeAccent.value;
    final syncedAcc = accId == 'system' ? null : resolveAccentColor(accId);
    var ownTheme = g.copyWith(accent: syncedAcc, clearAccent: accId == 'system');
    if (ownTheme.mode == 'pinned') {
      final firstArt = showcaseTracks.firstOrNull?.artwork;
      if (firstArt != null && firstArt.startsWith('https://')) {
        ownTheme = ownTheme.copyWith(art: firstArt);
      }
    }

    final seenArtists = <String>{};
    final dedupFollowed = <ProfileArtist>[];
    for (final a in flw) {
      final key = a.name.trim().toLowerCase();
      if (key.isEmpty || !seenArtists.add(key)) continue;
      dedupFollowed.add(
        ProfileArtist(source: a.source, name: a.name, avatar: a.avatar),
      );
    }

    final curTrack = () {
      try {
        final t = audio.current;
        if (t == null) return null;
        return ProfileTrack(
          source: t.source,
          id: t.id,
          title: t.title,
          artist: t.artist,
          artwork: t.artwork,
          durationSec: t.durationSec,
        );
      } catch (_) {
        return null;
      }
    }();

    final weekHours = wk?.days ?? bucketWeek ?? cachedOwnP?.stats?.weekHours;
    final libTracks =
        favs.length + pls.fold<int>(0, (sum, p) => sum + p.tracks.length);

    final profile = Profile(
      id: acc.id != 0 ? acc.id : (srvP?.id ?? cachedOwnP?.id ?? 0),
      name: acc.id != 0 ||
              (acc.displayName != null && acc.displayName!.isNotEmpty) ||
              (acc.username != null && acc.username!.isNotEmpty)
          ? acc.title
          : (srvP?.name ?? cachedOwnP?.name ?? acc.title),
      username: acc.username ?? srvP?.username ?? cachedOwnP?.username,
      avatarUrl: acc.avatarUrl ?? srvP?.avatarUrl ?? cachedOwnP?.avatarUrl,
      bannerUrl: bannerUrl,
      tester: acc.tester || (srvP?.tester ?? false) || (cachedOwnP?.tester ?? false),
      bio: bio ?? srvP?.bio ?? cachedOwnP?.bio,
      theme: ownTheme,
      activity: curTrack != null
          ? ProfileActivity(kind: ActivityKind.listening, track: curTrack)
          : const ProfileActivity(kind: ActivityKind.online),
      currentTrack: curTrack,
      showcase: showcaseTracks.isNotEmpty
          ? [for (final t in showcaseTracks) _toProfileTrack(t)]
          : (pinned.isNotEmpty && cachedOwnP?.showcase != null
              ? cachedOwnP!.showcase!
              : const []),
      stats: ProfileStats(
        hours: st?.hours ?? cachedOwnP?.stats?.hours ?? 0,
        plays: st?.plays ?? cachedOwnP?.stats?.plays ?? 0,
        topArtists: top.isNotEmpty ? top : (cachedOwnP?.stats?.topArtists ?? const []),
        tracksInLibrary: libTracks,
        weekHours: weekHours,
        dayParts: dayParts ?? cachedOwnP?.stats?.dayParts,
      ),
      playlists: localPlaylists,
      friends: fr?.friends ?? srvP?.friends ?? cachedOwnP?.friends ?? const [],
      friendsCount: fr?.friends.length ??
          srvP?.friendsCount ??
          cachedOwnP?.friendsCount ??
          0,
      followersCount: fr?.incoming.length ??
          srvP?.followersCount ??
          cachedOwnP?.followersCount ??
          0,
      followingCount: fr?.outgoing.length ??
          srvP?.followingCount ??
          cachedOwnP?.followingCount ??
          0,
      comments: srvP?.comments ?? cachedOwnP?.comments ?? const [],
      commentsTotal: srvP?.commentsTotal ?? cachedOwnP?.commentsTotal ?? 0,
      canComment: myHandle != null,
      joinedAt: acc.createdAt ?? srvP?.joinedAt ?? cachedOwnP?.joinedAt,
      followedArtists: dedupFollowed,
    );

    if (!networkFailed || cachedOwnP == null) {
      unawaited(
        _safeCall(
          () => setSetting(
            key: _cachedOwnProfileKey,
            value: jsonEncode(profile.toJson()),
          ),
        ),
      );
    }
    if (!networkFailed && myHandle != null && Api.instance.signedIn) {
      unawaited(publishProfile(profile, privacy));
    }

    final nextBundle = _ProfileBundle(
      profile: profile,
      isOwn: true,
      privacy: privacy,
      showcaseTracks: showcaseTracks,
      favorites: favs,
      playlists: pls,
      orderedTileIds: arrangedIds,
      incomingRequests: fr?.incoming ?? const [],
      outgoingRequests: fr?.outgoing ?? const [],
      weekData: wk,
      dayParts: dayParts,
      offline: networkFailed,
    );

    _memOwn = nextBundle;
    _memOwnId = acc.id;
    _syncWsTopic(profile.id);

    if (!mounted || seq != _loadSeq) return;
    setState(() {
      _bundle = nextBundle;
      _loading = false;
      _error = null;
      _likedKeys = {for (final t in favs) '${t.source}:${t.id}'};
    });
    _prefetchArtistAvatars(profile.stats?.topArtists ?? const []);
  }

  Future<void> _loadVisitor(
    int seq,
    String handle, {
    bool refresh = false,
    bool silent = false,
  }) async {
    if (!silent && _bundle == null && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }

    // Show disk cache immediately while live request runs.
    if (!silent && _bundle == null) {
      final cachedJson = await _safeCall(() => Api.instance.cachedUser(handle));
      if (cachedJson != null && mounted && seq == _loadSeq) {
        try {
          final parsed = _parseVisitorBundle(cachedJson);
          setState(() {
            _bundle = parsed;
            _loading = false;
          });
          _syncWsTopic(parsed.profile.id);
        } catch (_) {}
      }
    }

    if (!Api.instance.signedIn && _bundle == null) {
      if (!mounted || seq != _loadSeq) return;
      setState(() {
        _loading = false;
        _error = tr('Войди в аккаунт, чтобы просматривать профили');
      });
      return;
    }

    try {
      final raw = await Api.instance.user(handle, refresh: refresh);
      if (!mounted || seq != _loadSeq) return;
      final parsed = _parseVisitorBundle(raw);
      if (parsed.profile.id > 0 &&
          parsed.profile.id == Api.instance.account.value?.id) {
        await _loadOwn(seq, refresh: refresh);
        return;
      }
      _memVisitor[handle.toLowerCase()] = parsed;
      if (parsed.profile.handle.isNotEmpty) {
        _memVisitor[parsed.profile.handle.toLowerCase()] = parsed;
      }
      _syncWsTopic(parsed.profile.id);
      setState(() {
        _bundle = parsed;
        _loading = false;
        _error = null;
        _extraComments = const [];
      });
      _prefetchArtistAvatars(parsed.profile.stats?.topArtists ?? const []);
      _refreshFriendRoom(
        parsed.profile.handle.isNotEmpty ? parsed.profile.handle : handle,
      );
    } catch (e) {
      if (!mounted || seq != _loadSeq) return;
      final msg = e is ApiException && e.code == 'network'
          ? tr('Нет связи с сервером')
          : tr('Профиль не найден');
      setState(() {
        _loading = false;
        if (_bundle == null) _error = msg;
      });
    }
  }

  _ProfileBundle _parseVisitorBundle(Map<String, dynamic> raw) {
    final prof = profileFromServer(raw);
    List<ProfileUser> parseUsers(Object? list) {
      if (list is! List) return const [];
      return [
        for (final item in list)
          if (item is Map) parseProfileUser(Map<String, dynamic>.from(item)),
      ];
    }

    final followers = parseUsers(raw['followers']);
    final following = parseUsers(raw['following_users'] ?? raw['following']);
    return _ProfileBundle(
      profile: prof,
      isOwn: false,
      visitorFollowers: followers,
      visitorFollowing: following,
    );
  }

  void _refreshFriendRoom(String handle) {
    if (handle.isEmpty || _inTest) return;
    Api.instance.roomOf(handle).then((r) {
      if (!mounted) return;
      final code = r['code'] as String?;
      if (code != _friendRoomCode) {
        setState(() => _friendRoomCode = code);
      }
    }).catchError((_) {});
  }

  void _prefetchArtistAvatars(List<(String, int)> artists) {
    if (_inTest || artists.isEmpty) return;
    for (final (name, _) in artists.take(8)) {
      if (_artistAvatars.containsKey(name)) continue;
      unawaited(
        lookupArtistAvatar(name).then((url) {
          _artistAvatars[name] = url;
          if (mounted && url != null && url.isNotEmpty) {
            setState(() {});
          }
        }).catchError((_) {
          _artistAvatars.putIfAbsent(name, () => null);
        }),
      );
    }
  }

  ProfileTrack _toProfileTrack(Track t) => ProfileTrack(
        source: t.source,
        id: t.id,
        title: t.title,
        artist: t.artist,
        artwork: t.artwork,
        durationSec: t.durationSec,
      );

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

  Future<Track> _hydrateTrackFromProfileTrack(ProfileTrack pt) async {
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

  Future<Track?> _resolveTrack(ProfileTrack pt) async {
    final k = '${pt.source}:${pt.id}';
    final b = _bundle;
    if (b != null) {
      for (final t in b.showcaseTracks) {
        if ('${t.source}:${t.id}' == k) return t;
      }
      for (final t in b.favorites) {
        if ('${t.source}:${t.id}' == k) return t;
      }
    }
    return _safeCall(
      () => trackFromLink(
        source: pt.source,
        id: pt.id,
        title: pt.title,
        artist: pt.artist,
        artwork: pt.artwork,
      ),
    );
  }

  Future<void> _playShowcase(
    List<ProfileTrack> list, {
    int startIndex = 0,
    bool shuffle = false,
  }) async {
    if (list.isEmpty) return;
    tick();
    final target = list[startIndex.clamp(0, list.length - 1)];
    final targetKey = '${target.source}:${target.id}';
    if (!shuffle && _playingKey == targetKey) {
      try {
        if (_isPlaying) {
          await audio.pause();
        } else {
          await audio.play();
        }
        return;
      } catch (_) {}
    }

    final resolved = <Track>[];
    for (final pt in list) {
      final t = await _resolveTrack(pt);
      if (t != null) resolved.add(t);
    }
    if (resolved.isEmpty) return;
    final idx = startIndex.clamp(0, resolved.length - 1);
    try {
      await audio.playList(resolved, idx, shuffle: shuffle);
    } catch (_) {}
  }

  Future<void> _playSingleProfileTrack(ProfileTrack pt) async {
    tick();
    final t = await _resolveTrack(pt);
    if (t == null) return;
    try {
      await audio.playList([t], 0);
    } catch (_) {}
  }

  Future<void> _toggleShowcaseLike(ProfileTrack pt) async {
    tick();
    final key = '${pt.source}:${pt.id}';
    final wasLiked = _likedKeys.contains(key);
    final t = await _resolveTrack(pt);
    if (t == null) return;
    setState(() {
      final next = Set<String>.of(_likedKeys);
      wasLiked ? next.remove(key) : next.add(key);
      _likedKeys = next;
    });
    try {
      final liked = await toggleTrackFavoriteWithWave(t);
      favoritesVersion.value++;
      if (mounted) {
        setState(() {
          final next = Set<String>.of(_likedKeys);
          liked ? next.add(key) : next.remove(key);
          _likedKeys = next;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          final next = Set<String>.of(_likedKeys);
          wasLiked ? next.add(key) : next.remove(key);
          _likedKeys = next;
        });
      }
    }
  }

  Future<void> _shareProfile(Profile p) async {
    tick();
    final h = p.handle.isNotEmpty ? p.handle : _cleanHandle;
    if (h.isEmpty) {
      _snack(tr('Задай ник в настройках, чтобы делиться профилем'));
      return;
    }
    final url = profileLink(h);
    await Clipboard.setData(ClipboardData(text: url));
    if (mounted) {
      _snack(tr('Ссылка на профиль скопирована'));
    }
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _handleFriendAction(Profile p, {bool decline = false}) async {
    if (_busyFriend) return;
    final prevState = p.friendState;
    final targetHandle = p.handle.isNotEmpty ? p.handle : _cleanHandle;
    if (targetHandle.isEmpty) return;

    if (decline ||
        prevState == FriendState.friends ||
        prevState == FriendState.outgoing) {
      final title = decline
          ? tr('Отклонить заявку?')
          : (prevState == FriendState.friends
              ? tr('Удалить из друзей?')
              : tr('Отменить заявку?'));
      final msg = decline
          ? tr('Заявка в друзья от «{name}» будет отклонена.')
              .replaceAll('{name}', p.name)
          : (prevState == FriendState.friends
              ? tr('Пользователь «{name}» будет удалён из списка друзей.')
                  .replaceAll('{name}', p.name)
              : tr('Отправленная заявка в друзья будет отменена.'));
      final ok = await showPolyConfirmDialog(context, title: title, message: msg);
      if (!ok || !mounted) return;
    }

    final nextState = decline
        ? FriendState.none
        : switch (prevState) {
            FriendState.none => FriendState.outgoing,
            FriendState.incoming => FriendState.friends,
            FriendState.friends || FriendState.outgoing => FriendState.none,
          };

    setState(() {
      _busyFriend = true;
      _bundle = _bundle?.copyWith(
        profile: p.copyWith(friendState: nextState),
      );
    });

    try {
      if (!decline &&
          (prevState == FriendState.none || prevState == FriendState.incoming)) {
        final r = await Api.instance.addFriend(targetHandle);
        if (r['state'] == 'friends') {
          _snack(tr('Добавлен в друзья'));
        } else {
          _snack(tr('Заявка отправлена'));
        }
      } else {
        await Api.instance.removeFriend(targetHandle);
        _snack(
          decline
              ? tr('Заявка отклонена')
              : (prevState == FriendState.outgoing
                  ? tr('Заявка отменена')
                  : tr('Удалён из друзей')),
        );
      }
      invalidateProfileCache();
      profileVersion.value++;
      await _loadProfile(refresh: true, silent: true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _bundle = _bundle?.copyWith(
            profile: p.copyWith(friendState: prevState),
          );
        });
      }
      final msg = e is ApiException && e.message != 'network'
          ? e.message
          : tr('Не получилось — проверь интернет');
      _snack(msg);
    } finally {
      if (mounted) setState(() => _busyFriend = false);
    }
  }

  Future<void> _listenTogetherWith(Profile p) async {
    if (_busyRoom) return;
    final targetHandle = p.handle.isNotEmpty ? p.handle : _cleanHandle;
    if (targetHandle.isEmpty) return;

    setState(() => _busyRoom = true);
    try {
      final latestCode = await Api.instance
          .roomOf(targetHandle)
          .then((r) => r['code'] as String?, onError: (_) => _friendRoomCode);
      if (mounted && latestCode != _friendRoomCode) {
        setState(() => _friendRoomCode = latestCode);
      }
      if (!mounted) return;
      if (latestCode != null && latestCode.isNotEmpty) {
        if (Together.instance.code != latestCode) {
          await joinRoom(context, latestCode);
        }
        if (mounted && Together.instance.active) {
          widget.nav.selectTab(DesktopNavTab.together);
        }
        return;
      }
      if (!Together.instance.active) {
        await Together.instance.create();
      }
      await Together.instance.invite(targetHandle);
      if (!mounted) return;
      _snack(tr('Приглашение отправлено'));
      widget.nav.selectTab(DesktopNavTab.together);
    } on ApiException catch (e) {
      _snack(
        e.message == 'network' ? tr('Не получилось — проверь интернет') : e.message,
      );
    } catch (_) {
      _snack(tr('Не получилось — проверь интернет'));
    } finally {
      if (mounted) setState(() => _busyRoom = false);
    }
  }

  Future<void> _submitComment(Profile p) async {
    final text = _commentCtrl.text.trim();
    if (text.isEmpty || _postingComment) return;
    final targetHandle = p.handle.isNotEmpty ? p.handle : _cleanHandle;
    if (targetHandle.isEmpty) {
      _snack(tr('Войди в аккаунт, чтобы оставлять комментарии'));
      return;
    }
    setState(() => _postingComment = true);
    _commentCtrl.clear();
    try {
      await postProfileComment(context, targetHandle, text);
      if (mounted) {
        await _loadProfile(refresh: true, silent: true);
      }
    } finally {
      if (mounted) setState(() => _postingComment = false);
    }
  }

  Future<void> _loadMoreComments(Profile p) async {
    if (_loadingMoreComments) return;
    final targetHandle = p.handle.isNotEmpty ? p.handle : _cleanHandle;
    if (targetHandle.isEmpty) return;
    final all = <ProfileComment>[
      ...(p.comments ?? const <ProfileComment>[]),
      ..._extraComments,
    ];
    final lastId = all.isEmpty ? null : all.last.id;
    if (lastId == null || lastId <= 0) return;

    setState(() => _loadingMoreComments = true);
    try {
      final r = await Api.instance.comments(
        targetHandle,
        before: lastId,
        refresh: true,
      );
      final rawList = r['comments'] as List? ?? const [];
      final parsed = [
        for (final c in rawList)
          if (c is Map)
            ProfileComment.fromJson(Map<String, dynamic>.from(c)),
      ];
      if (!mounted) return;
      final existingIds = {for (final x in all) x.id};
      setState(() {
        _extraComments = [
          ..._extraComments,
          for (final c in parsed)
            if (!existingIds.contains(c.id)) c,
        ];
      });
    } catch (_) {
      _snack(tr('Не получилось — проверь интернет'));
    } finally {
      if (mounted) setState(() => _loadingMoreComments = false);
    }
  }

  Future<void> _openEditProfileDialog(_ProfileBundle b) async {
    final changed = await showDialog<bool>(
      context: context,
      builder: (ctx) => _EditProfileDialog(
        initialBio: b.profile.bio ?? '',
        initialBannerUrl: b.profile.bannerUrl,
      ),
    );
    if (changed == true && mounted) {
      profileVersion.value++;
      await _loadProfile(refresh: true, silent: true);
    }
  }

  Future<void> _openShowcasePickerDialog(_ProfileBundle b) async {
    final picked = await showDialog<List<Track>>(
      context: context,
      builder: (ctx) => _ShowcasePickerDialog(
        initialPicked: b.showcaseTracks,
        initialFavorites: b.favorites,
      ),
    );
    if (picked == null || !mounted) return;

    final keys = [for (final t in picked) '${t.source}:${t.id}'];
    final meta = <String, dynamic>{
      for (final t in picked)
        '${t.source}:${t.id}': _toProfileTrack(t).toJson(),
    };
    await _safeCall(() => setSetting(key: _showcaseKey, value: jsonEncode(keys)));
    await _safeCall(
      () => setSetting(key: _showcaseMetaKey, value: jsonEncode(meta)),
    );
    if (appGradient.value.mode == 'pinned') {
      final firstArt = picked.firstOrNull?.artwork;
      final valid = firstArt != null && firstArt.startsWith('https://');
      await _safeCall(
        () => saveAppGradient(
          appGradient.value.copyWith(
            art: valid ? firstArt : null,
            clearArt: !valid,
          ),
        ),
      );
    }

    final updatedProfile = b.profile.copyWith(
      showcase: [for (final t in picked) _toProfileTrack(t)],
    );
    setState(() {
      _bundle = b.copyWith(
        profile: updatedProfile,
        showcaseTracks: picked,
      );
    });
    _memOwn = _bundle;
    profileVersion.value++;
    unawaited(_safeCall(() => syncNow()));
    if (Api.instance.signedIn) {
      unawaited(publishProfile(updatedProfile, b.privacy));
    }
    _snack(tr('Витрина обновлена'));
  }

  Future<void> _openSocialDialog(_ProfileBundle b, int initialTab) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => _SocialConnectionsDialog(
        bundle: b,
        initialTab: initialTab,
        nav: widget.nav,
        onMutated: () {
          invalidateProfileCache();
          profileVersion.value++;
          unawaited(_loadProfile(refresh: true, silent: true));
        },
      ),
    );
  }

  Color _ambientGlowColor(ColorScheme cs, _ProfileBundle b) {
    final th = b.profile.theme;
    if (th != null) {
      if (th.mode == 'color' && th.color != null) return th.color!;
      if (th.accent != null) return th.accent!;
    }
    return cs.primaryContainer;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;

    if (_loading && _bundle == null) {
      return Stack(
        children: [
          if (!_isOwnRoute)
            Positioned(top: 10, left: 22, child: _buildBackPill(context)),
          const Center(child: CircularProgressIndicator()),
        ],
      );
    }

    if (_error != null && _bundle == null) {
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Container(
            padding: const EdgeInsets.all(28),
            decoration: BoxDecoration(
              color: DesktopTokens.cardSurface(context),
              borderRadius: BorderRadius.circular(28),
              border: DesktopTokens.panelBorder(context),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.person_off_rounded, size: 44, color: cs.onSurfaceVariant),
                const SizedBox(height: 12),
                Text(
                  _error!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 18),
                Wrap(
                  spacing: 10,
                  runSpacing: 8,
                  alignment: WrapAlignment.center,
                  children: [
                    if (!_isOwnRoute)
                      OutlinedButton.icon(
                        onPressed: widget.nav.goBack,
                        icon: const Icon(Icons.arrow_back_rounded, size: 18),
                        label: Text(tr('Назад')),
                      ),
                    FilledButton.tonalIcon(
                      onPressed: () => _loadProfile(refresh: true),
                      icon: const Icon(Icons.refresh_rounded, size: 18),
                      label: Text(tr('Повторить')),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }

    final b = _bundle!;

    if (!b.isOwn && b.profile.theme != null) {
      final pinnedArt = b.profile.showcase?.firstOrNull?.artwork;
      return ClipRRect(
        borderRadius: const BorderRadius.vertical(
          bottom: Radius.circular(DesktopTokens.panelRadius - 1),
        ),
        child: VisitorProfileThemeScope(
          visitorTheme: b.profile.theme,
          pinnedShowcaseArt: pinnedArt,
          builder: (themedCtx, hasGradient) => _ProfileGlassScope(
            glass: hasGradient,
            child: _buildProfileBody(
              themedCtx,
              b,
              showAmbientGlow: hasGradient,
            ),
          ),
        ),
      );
    }

    return _buildProfileBody(
      context,
      b,
      showAmbientGlow: DesktopTokens.isGlass(),
    );
  }

  Widget _buildProfileBody(
    BuildContext context,
    _ProfileBundle b, {
    required bool showAmbientGlow,
  }) {
    final cs = Theme.of(context).colorScheme;
    final p = b.profile;
    final glowColor = _ambientGlowColor(cs, b);

    return Stack(
      children: [
        // Soft edge-free elliptical glow when backdrop gradient mode is enabled.
        if (showAmbientGlow)
          Positioned.fill(
            child: RepaintBoundary(
              child: IgnorePointer(
                child: DesktopSmoothEllipticalGlow(
                  color: glowColor,
                  alignment: const Alignment(-0.55, -0.78),
                  radiusX: 0.72,
                  radiusY: 0.48,
                  opacity: 0.24,
                ),
              ),
            ),
          ),
        SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(22, 8, 22, 32),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!_isOwnRoute) ...[
                Align(
                  alignment: Alignment.centerLeft,
                  child: _buildBackPill(context),
                ),
                const SizedBox(height: 12),
              ],
              DesktopCascadeItem(
                index: 0,
                child: _buildHeroCard(context, b),
              ),
              if (b.offline) ...[
                const SizedBox(height: 12),
                _buildOfflineRow(context),
              ],
              const SizedBox(height: 16),
              DesktopCascadeItem(
                index: 1,
                child: _buildBentoMainGrid(context, b),
              ),
              if (_hasStatsSection(b)) ...[
                const SizedBox(height: 16),
                DesktopCascadeItem(
                  index: 2,
                  child: _buildBentoStatsSection(context, b),
                ),
              ],
              if (_hasPlaylistsSection(b)) ...[
                const SizedBox(height: 16),
                DesktopCascadeItem(
                  index: 3,
                  child: _buildPlaylistsSection(context, b),
                ),
              ],
              if (p.joinedAt != null) ...[
                const SizedBox(height: 24),
                _buildJoinedFooter(context, p.joinedAt!),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildBackPill(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: _ProfileGlassScope.cardSurface(context),
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () {
          tick();
          widget.nav.goBack();
        },
        child: Container(
          height: 36,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: _ProfileGlassScope.panelBorder(context),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.arrow_back_rounded, size: 17, color: cs.onSurface),
              const SizedBox(width: 6),
              Text(
                tr('Назад'),
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  color: cs.onSurface,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildOfflineRow(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: _ProfileGlassScope.cardSurface(context),
        borderRadius: BorderRadius.circular(18),
        border: _ProfileGlassScope.panelBorder(context),
      ),
      child: Row(
        children: [
          Icon(Icons.cloud_off_rounded, size: 18, color: cs.onSurfaceVariant),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              tr('Нет связи с сервером — показан локальный профиль'),
              style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
            ),
          ),
          TextButton(
            onPressed: () => _loadProfile(refresh: true),
            child: Text(tr('Повторить')),
          ),
        ],
      ),
    );
  }

  // ─────────────────────────────────── 1. Hero .ph / .ph.withban card
  Widget _buildHeroCard(BuildContext context, _ProfileBundle b) {
    final cs = Theme.of(context).colorScheme;
    final p = b.profile;
    final banUrl = p.bannerUrl;
    final hasBanner = banUrl != null && banUrl.isNotEmpty;
    final surface = _ProfileGlassScope.cardSurface(context);

    return LayoutBuilder(
      builder: (context, c) {
        final compact = c.maxWidth < 760;
        final banH = hasBanner
            ? (c.maxWidth * 0.16).clamp(136.0, 188.0).roundToDouble()
            : 0.0;
        final avatarSize = compact ? 80.0 : 104.0;
        final overlap = hasBanner ? (compact ? 44.0 : 56.0) : 0.0;
        final padH = compact ? 20.0 : 26.0;
        final padV = compact ? 20.0 : 24.0;

        final avatar = _buildHeroAvatar(
          context,
          p,
          size: avatarSize,
          ringColor: Color.alphaBlend(
            surface.withValues(alpha: 0.98),
            DesktopTokens.s2,
          ),
        );
        final identity = _buildHeroIdentity(context, b, compact: compact);
        final actions = _buildHeroActions(context, b);

        return Container(
          decoration: BoxDecoration(
            color: surface,
            borderRadius: BorderRadius.circular(DesktopTokens.panelRadius),
          ),
          foregroundDecoration: BoxDecoration(
            borderRadius: BorderRadius.circular(DesktopTokens.panelRadius),
            border: _ProfileGlassScope.panelBorder(context),
          ),
          clipBehavior: Clip.antiAlias,
          child: Stack(
            children: [
              if (hasBanner)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  height: banH,
                  child: _buildBannerStrip(context, banUrl),
                ),
              const Positioned.fill(
                child: IgnorePointer(
                  child: PolySilkWave(
                    showGlow: false,
                    intensity: 0.48,
                    amplitudeScale: 0.85,
                    verticalCenter: 0.82,
                  ),
                ),
              ),
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    padH,
                    hasBanner ? (banH - overlap) : padV,
                    padH,
                    padV,
                  ),
                  child: compact
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                avatar,
                                const SizedBox(width: 16),
                                Expanded(
                                  child: Padding(
                                    padding: EdgeInsets.only(
                                      top: hasBanner ? overlap + 10 : 0,
                                    ),
                                    child: identity,
                                  ),
                                ),
                              ],
                            ),
                            if (actions != null) ...[
                              const SizedBox(height: 14),
                              actions,
                            ],
                          ],
                        )
                      : Row(
                          crossAxisAlignment: hasBanner
                              ? CrossAxisAlignment.start
                              : CrossAxisAlignment.center,
                          children: [
                            avatar,
                            const SizedBox(width: 22),
                            Expanded(
                              child: Padding(
                                padding: EdgeInsets.only(
                                  top: hasBanner ? overlap + 14 : 0,
                                ),
                                child: identity,
                              ),
                            ),
                            if (actions != null) ...[
                              const SizedBox(width: 16),
                              Padding(
                                padding: EdgeInsets.only(
                                  top: hasBanner ? overlap + 14 : 0,
                                ),
                                child: Align(
                                  alignment: Alignment.topRight,
                                  child: actions,
                                ),
                              ),
                            ],
                          ],
                        ),
                ),
                // Soft fallback glow when no banner is set and backdrop mode is enabled.
                if (!hasBanner && _ProfileGlassScope.isGlassOf(context))
                  Positioned.fill(
                    child: IgnorePointer(
                      child: DesktopSmoothEllipticalGlow(
                        color: cs.primaryContainer,
                        alignment: const Alignment(-0.85, -0.6),
                        radiusX: 0.42,
                        radiusY: 0.72,
                        opacity: 0.14,
                      ),
                    ),
                  ),
              ],
            ),
        );
      },
    );
  }

  Widget _buildBannerStrip(
    BuildContext context,
    String bannerUrl,
  ) {
    final cs = Theme.of(context).colorScheme;
    return RepaintBoundary(
      child: ShaderMask(
        blendMode: BlendMode.dstIn,
        shaderCallback: (rect) => const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            Color(0xE8FFFFFF),
            Color(0xFFFFFFFF),
            Color(0x99FFFFFF),
            Color(0x26FFFFFF),
            Color(0x00FFFFFF),
            Color(0x00FFFFFF),
          ],
          stops: [0.0, 0.30, 0.62, 0.85, 0.96, 1.0],
        ).createShader(rect),
        child: SizedBox.expand(
          child: Image(
            image: artProvider(bannerUrl, size: 1024),
            fit: BoxFit.cover,
            filterQuality: FilterQuality.medium,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [
                    cs.primaryContainer.withValues(alpha: 0.55),
                    cs.tertiaryContainer.withValues(alpha: 0.35),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildHeroAvatar(
    BuildContext context,
    Profile p, {
    required double size,
    required Color ringColor,
  }) {
    final cs = Theme.of(context).colorScheme;
    final hasArt = p.avatarUrl != null && p.avatarUrl!.isNotEmpty;
    final fallbackBg = Color.alphaBlend(
      cs.primaryContainer.withValues(alpha: 1.0),
      DesktopTokens.s2,
    );
    final letter =
        (p.name.isEmpty ? '?' : p.name).characters.first.toUpperCase();
    final act = p.activity;
    final isLive = p.currentTrack != null ||
        (act != null &&
            (act.kind == ActivityKind.online ||
                act.kind == ActivityKind.listening));
    final fallbackChild = ColoredBox(
      color: fallbackBg,
      child: Center(
        child: Text(
          letter,
          style: TextStyle(
            fontSize: size * 0.38,
            fontWeight: FontWeight.w800,
            color: cs.onPrimaryContainer,
          ),
        ),
      ),
    );

    return SizedBox.square(
      dimension: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          SizedBox.square(
            dimension: size,
            child: Container(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: hasArt ? DesktopTokens.s3 : fallbackBg,
                boxShadow: [
                  BoxShadow(
                    color: ringColor,
                    spreadRadius: 4.5,
                  ),
                ],
              ),
              foregroundDecoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: Colors.white.withValues(alpha: 0.08),
                  width: 1.0,
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: Padding(
                padding: const EdgeInsets.all(0.5),
                child: ClipOval(
                  child: hasArt
                      ? SizedBox.expand(
                          child: Image(
                            image: artProvider(p.avatarUrl!, size: size),
                            fit: BoxFit.cover,
                            gaplessPlayback: true,
                            errorBuilder: (_, _, _) => fallbackChild,
                          ),
                        )
                      : fallbackChild,
                ),
              ),
            ),
          ),
          if (isLive)
            Positioned(
              right: 3,
              bottom: 3,
              child: Container(
                width: 18,
                height: 18,
                decoration: BoxDecoration(
                  color: DesktopTokens.ok,
                  shape: BoxShape.circle,
                  border: Border.all(color: ringColor, width: 3.5),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildHeroIdentity(
    BuildContext context,
    _ProfileBundle b, {
    required bool compact,
  }) {
    final cs = Theme.of(context).colorScheme;
    final p = b.profile;
    final handle = p.handle;
    final act = p.activity;
    final liveTrack = p.currentTrack ??
        (act?.kind == ActivityKind.listening ? act?.track : null);

    final subItems = <Widget>[];
    if (handle.isNotEmpty) {
      subItems.add(
        Text(
          '@$handle',
          style: TextStyle(fontSize: 13.5, color: cs.onSurfaceVariant),
        ),
      );
    }
    if (liveTrack != null) {
      subItems.add(
        InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: () => _playSingleProfileTrack(liveTrack),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  color: cs.primary,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  tr('Слушает: {track}')
                      .replaceAll('{track}', liveTrack.title),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: cs.primary,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    } else if (act?.kind == ActivityKind.online) {
      subItems.add(
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 7,
              height: 7,
              decoration: const BoxDecoration(
                color: DesktopTokens.ok,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              tr('В сети'),
              style: const TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
                color: DesktopTokens.ok,
              ),
            ),
          ],
        ),
      );
    } else if (act?.lastSeen != null) {
      subItems.add(
        Text(
          '${tr('был(а)')} ${relTime(act!.lastSeen!)}',
          style: TextStyle(fontSize: 13.5, color: cs.onSurfaceVariant),
        ),
      );
    }

    final counters = _buildHeroCounters(context, b);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Flexible(
              child: Text(
                p.name.isEmpty ? 'Poly Music' : p.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: compact ? 24 : 30,
                  fontWeight: FontWeight.w800,
                  letterSpacing: -0.6,
                  height: 1.1,
                ),
              ),
            ),
            if (p.tester) ...[
              const SizedBox(width: 10),
              const BetaBadge(size: 32),
            ],
          ],
        ),
        if (subItems.isNotEmpty) ...[
          const SizedBox(height: 6),
          Wrap(
            spacing: 10,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (var i = 0; i < subItems.length; i++) ...[
                if (i > 0) _dotSep(cs),
                subItems[i],
              ],
            ],
          ),
        ],
        if (p.bio != null && p.bio!.trim().isNotEmpty) ...[
          const SizedBox(height: 6),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 560),
            child: Text(
              p.bio!.trim(),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 14,
                height: 1.45,
                color: cs.onSurface.withValues(alpha: 0.88),
              ),
            ),
          ),
        ],
        if (counters.isNotEmpty) ...[
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              for (var i = 0; i < counters.length; i++) ...[
                if (i > 0) _dotSep(cs),
                counters[i],
              ],
            ],
          ),
        ],
      ],
    );
  }

  Widget _dotSep(ColorScheme cs) => Container(
        width: 3,
        height: 3,
        decoration: BoxDecoration(
          color: cs.outline,
          shape: BoxShape.circle,
        ),
      );

  List<Widget> _buildHeroCounters(BuildContext context, _ProfileBundle b) {
    final p = b.profile;
    final items = <Widget>[];
    final followedCount = (p.followedArtists ?? const []).length;
    final hasSocial = b.isOwn ||
        p.friendsCount != null ||
        p.followersCount != null ||
        p.followingCount != null ||
        followedCount > 0;

    if (hasSocial) {
      final nFr = p.friendsCount ?? 0;
      final nFlw = p.followersCount ?? 0;
      final nSub = (p.followingCount ?? 0) + followedCount;
      items.add(
        _CounterPill(
          count: nFr,
          label: plural(nFr, 'друг', 'друга', 'друзей', 'friend', 'friends'),
          onTap: () => _openSocialDialog(b, 0),
        ),
      );
      items.add(
        _CounterPill(
          count: nFlw,
          label: plural(
            nFlw,
            'подписчик',
            'подписчика',
            'подписчиков',
            'follower',
            'followers',
          ),
          onTap: () => _openSocialDialog(b, 1),
        ),
      );
      items.add(
        _CounterPill(
          count: nSub,
          label: plural(
            nSub,
            'подписка',
            'подписки',
            'подписок',
            'following',
            'following',
          ),
          onTap: () => _openSocialDialog(b, 2),
        ),
      );
    }

    if (b.isOwn) {
      items.add(
        _CounterPill(
          count: b.favorites.length,
          label: tr('в любимых'),
          onTap: () {
            tick();
            widget.nav.selectTab(DesktopNavTab.favorites);
          },
        ),
      );
    }

    return items;
  }

  Widget? _buildHeroActions(BuildContext context, _ProfileBundle b) {
    final cs = Theme.of(context).colorScheme;
    final p = b.profile;

    if (b.isOwn) {
      return Wrap(
        spacing: 6,
        runSpacing: 6,
        alignment: WrapAlignment.end,
        children: [
          IconButton.filledTonal(
            tooltip: tr('Редактировать профиль'),
            onPressed: () => _openEditProfileDialog(b),
            icon: const Icon(Icons.edit_rounded, size: 20),
          ),
          IconButton.filledTonal(
            tooltip: tr('Настроить витрину'),
            onPressed: () => _openShowcasePickerDialog(b),
            icon: const Icon(Icons.push_pin_rounded, size: 20),
          ),
          if (p.handle.isNotEmpty)
            IconButton.filledTonal(
              tooltip: tr('Поделиться профилем'),
              onPressed: () => _shareProfile(p),
              icon: const Icon(Icons.share_rounded, size: 20),
            ),
          IconButton.filledTonal(
            tooltip: tr('Настройки'),
            onPressed: () {
              tick();
              widget.nav.selectTab(DesktopNavTab.settings);
            },
            icon: const Icon(Icons.settings_rounded, size: 20),
          ),
        ],
      );
    }

    final targetHandle = p.handle.isNotEmpty ? p.handle : _cleanHandle;
    if (targetHandle.isEmpty) return null;

    final friendWidgets = <Widget>[];
    switch (p.friendState) {
      case FriendState.none:
        friendWidgets.add(
          FilledButton.icon(
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 38),
              padding: const EdgeInsets.symmetric(horizontal: 14),
            ),
            onPressed: _busyFriend ? null : () => _handleFriendAction(p),
            icon: const Icon(Icons.person_add_rounded, size: 18),
            label: Text(tr('В друзья')),
          ),
        );
      case FriendState.outgoing:
        friendWidgets.add(
          IconButton.filledTonal(
            tooltip: tr('Отменить заявку'),
            style: IconButton.styleFrom(
              backgroundColor: cs.primaryContainer,
              foregroundColor: cs.onPrimaryContainer,
            ),
            onPressed: _busyFriend ? null : () => _handleFriendAction(p),
            icon: const Icon(Icons.schedule_rounded, size: 20),
          ),
        );
      case FriendState.incoming:
        friendWidgets.add(
          FilledButton.icon(
            style: FilledButton.styleFrom(
              minimumSize: const Size(0, 38),
              padding: const EdgeInsets.symmetric(horizontal: 14),
            ),
            onPressed: _busyFriend ? null : () => _handleFriendAction(p),
            icon: const Icon(Icons.check_rounded, size: 18),
            label: Text(tr('Принять')),
          ),
        );
        friendWidgets.add(
          IconButton.filledTonal(
            tooltip: tr('Отклонить заявку'),
            onPressed:
                _busyFriend ? null : () => _handleFriendAction(p, decline: true),
            icon: const Icon(Icons.close_rounded, size: 20),
          ),
        );
      case FriendState.friends:
        friendWidgets.add(
          IconButton.filledTonal(
            tooltip: tr('В друзьях (нажмите, чтобы удалить)'),
            style: IconButton.styleFrom(
              backgroundColor: cs.primaryContainer,
              foregroundColor: cs.onPrimaryContainer,
            ),
            onPressed: _busyFriend ? null : () => _handleFriendAction(p),
            icon: const Icon(Icons.how_to_reg_rounded, size: 20),
          ),
        );
    }

    return Wrap(
      spacing: 6,
      runSpacing: 6,
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        ...friendWidgets,
        IconButton.filledTonal(
          tooltip: _friendRoomCode != null && _friendRoomCode!.isNotEmpty
              ? tr('Присоединиться к комнате')
              : tr('Слушать вместе'),
          onPressed: _busyRoom ? null : () => _listenTogetherWith(p),
          icon: Badge(
            isLabelVisible:
                _friendRoomCode != null && _friendRoomCode!.isNotEmpty,
            smallSize: 8,
            backgroundColor: cs.primary,
            child: const Icon(Icons.groups_rounded, size: 20),
          ),
        ),
        IconButton.filledTonal(
          tooltip: tr('Поделиться профилем'),
          onPressed: () => _shareProfile(p),
          icon: const Icon(Icons.share_rounded, size: 20),
        ),
      ],
    );
  }

  // ─────────────────────────────────── 2. Two-column .pf-grid
  Widget _buildBentoMainGrid(BuildContext context, _ProfileBundle b) {
    final p = b.profile;
    final showcaseList = p.showcase;
    final hasShowcase =
        b.isOwn || (showcaseList != null && showcaseList.isNotEmpty);
    final topArtists = p.stats?.topArtists ?? const <(String, int)>[];
    final hasArtists = topArtists.isNotEmpty;
    final hasComments = p.comments != null || p.commentsClosed || b.isOwn;

    final leftSecs = <Widget>[
      if (hasShowcase) _buildShowcaseSection(context, b),
    ];
    final rightSecs = <Widget>[
      if (hasArtists) _buildTopArtistsSection(context, topArtists),
      if (hasComments) _buildCommentsSection(context, b),
    ];

    if (leftSecs.isEmpty && rightSecs.isEmpty) {
      return const SizedBox.shrink();
    }

    return LayoutBuilder(
      builder: (context, c) {
        final twoCols =
            c.maxWidth >= 840 && leftSecs.isNotEmpty && rightSecs.isNotEmpty;
        if (!twoCols) {
          final all = [...leftSecs, ...rightSecs];
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < all.length; i++) ...[
                if (i > 0) const SizedBox(height: 16),
                all[i],
              ],
            ],
          );
        }

        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              flex: 108,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < leftSecs.length; i++) ...[
                    if (i > 0) const SizedBox(height: 16),
                    leftSecs[i],
                  ],
                ],
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              flex: 92,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < rightSecs.length; i++) ...[
                    if (i > 0) const SizedBox(height: 16),
                    rightSecs[i],
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _sectionCard(
    BuildContext context, {
    required Widget header,
    required Widget child,
  }) {
    return Container(
      padding: const EdgeInsets.fromLTRB(22, 20, 22, 20),
      decoration: BoxDecoration(
        color: _ProfileGlassScope.cardSurface(context),
        borderRadius: BorderRadius.circular(DesktopTokens.panelRadius),
        border: _ProfileGlassScope.panelBorder(context),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          header,
          const SizedBox(height: 14),
          child,
        ],
      ),
    );
  }

  Widget _sectionHeader(
    BuildContext context, {
    required String title,
    int? count,
    Widget? trailing,
  }) {
    final cs = Theme.of(context).colorScheme;
    return SizedBox(
      height: 34,
      child: Row(
        children: [
          Text(
            title,
            style: const TextStyle(
              fontSize: 17,
              fontWeight: FontWeight.w700,
              letterSpacing: -0.2,
            ),
          ),
          if (count != null && count > 0) ...[
            const SizedBox(width: 8),
            Container(
              height: 22,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: _ProfileGlassScope.elevatedSurface(context),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                '$count',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: cs.onSurfaceVariant,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
          const Spacer(),
          ?trailing,
        ],
      ),
    );
  }

  // ── Left Column: Витрина (.pshow-hero + .pshow-rows + add slot)
  Widget _buildShowcaseSection(BuildContext context, _ProfileBundle b) {
    final cs = Theme.of(context).colorScheme;
    final list = (b.profile.showcase ?? const []).take(showcaseMax).toList();

    final actions = list.isEmpty
        ? null
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton.filledTonal(
                visualDensity: VisualDensity.compact,
                tooltip: tr('Слушать витрину'),
                onPressed: () => _playShowcase(list, startIndex: 0),
                icon: const Icon(Icons.play_arrow_rounded, size: 20),
              ),
              if (list.length > 1) ...[
                const SizedBox(width: 4),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: tr('Вперемешку'),
                  onPressed: () =>
                      _playShowcase(list, startIndex: 0, shuffle: true),
                  icon: const Icon(Icons.shuffle_rounded, size: 18),
                ),
              ],
              if (b.isOwn) ...[
                const SizedBox(width: 4),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: tr('Изменить витрину'),
                  onPressed: () => _openShowcasePickerDialog(b),
                  icon: const Icon(Icons.edit_rounded, size: 18),
                ),
              ],
            ],
          );

    return _sectionCard(
      context,
      header: _sectionHeader(
        context,
        title: tr('Витрина'),
        count: list.length,
        trailing: actions,
      ),
      child: list.isEmpty
          ? Container(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
              decoration: BoxDecoration(
                color: _ProfileGlassScope.elevatedSurface(context)
                    .withValues(alpha: 0.55),
                borderRadius: BorderRadius.circular(22),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    width: 48,
                    height: 48,
                    decoration: BoxDecoration(
                      color: cs.primaryContainer,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: Icon(
                      Icons.push_pin_rounded,
                      size: 24,
                      color: cs.primary,
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    tr('Ваша музыкальная визитка'),
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      fontSize: 15.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 4),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 320),
                    child: Text(
                      tr('Закрепите до {n} любимых треков — главный трек станет обложкой витрины')
                          .replaceAll('{n}', '$showcaseMax'),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.4,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  FilledButton.icon(
                    onPressed: () => _openShowcasePickerDialog(b),
                    icon: const Icon(Icons.add_rounded, size: 18),
                    label: Text(tr('Выбрать треки')),
                  ),
                ],
              ),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _ShowcaseHeroCard(
                  track: list.first,
                  solo: list.length == 1,
                  inTest: _inTest,
                  isCurrent: _playingKey ==
                      '${list.first.source}:${list.first.id}',
                  isPlaying: _isPlaying &&
                      _playingKey == '${list.first.source}:${list.first.id}',
                  isLiked: _likedKeys.contains(
                    '${list.first.source}:${list.first.id}',
                  ),
                  onPlay: () => _playShowcase(list, startIndex: 0),
                  onToggleLike: () => _toggleShowcaseLike(list.first),
                  onArtistTap: () {
                    if (list.first.artist.trim().isNotEmpty) {
                      widget.nav.openArtistView(
                        list.first.artist,
                        source: list.first.source,
                      );
                    }
                  },
                  onMenu: () async {
                    final known = await _resolveTrack(list.first);
                    if (context.mounted) {
                      unawaited(
                        openProfileTrackMenu(
                          context,
                          list.first,
                          knownTrack: known,
                        ),
                      );
                    }
                  },
                ),
                if (list.length > 1) ...[
                  const SizedBox(height: 8),
                  for (var i = 1; i < list.length; i++) ...[
                    if (i > 1) const SizedBox(height: 6),
                    _ShowcaseRankRow(
                      rank: i + 1,
                      track: list[i],
                      isCurrent:
                          _playingKey == '${list[i].source}:${list[i].id}',
                      isPlaying: _isPlaying &&
                          _playingKey == '${list[i].source}:${list[i].id}',
                      isLiked: _likedKeys.contains(
                        '${list[i].source}:${list[i].id}',
                      ),
                      onPlay: () => _playShowcase(list, startIndex: i),
                      onToggleLike: () => _toggleShowcaseLike(list[i]),
                      onArtistTap: () {
                        if (list[i].artist.trim().isNotEmpty) {
                          widget.nav.openArtistView(
                            list[i].artist,
                            source: list[i].source,
                          );
                        }
                      },
                      onMenu: () async {
                        final known = await _resolveTrack(list[i]);
                        if (context.mounted) {
                          unawaited(
                            openProfileTrackMenu(
                              context,
                              list[i],
                              knownTrack: known,
                            ),
                          );
                        }
                      },
                    ),
                  ],
                ],
                if (b.isOwn && list.length < showcaseMax) ...[
                  const SizedBox(height: 8),
                  _ShowcaseAddSlot(
                    currentCount: list.length,
                    maxCount: showcaseMax,
                    onTap: () => _openShowcasePickerDialog(b),
                  ),
                ],
              ],
            ),
    );
  }

  // ── Right Column A: Любимые артисты (.pf-arts)
  Widget _buildTopArtistsSection(
    BuildContext context,
    List<(String, int)> artists,
  ) {
    final cs = Theme.of(context).colorScheme;
    final list = artists.take(8).toList();
    return _sectionCard(
      context,
      header: _sectionHeader(context, title: tr('Любимые артисты')),
      child: LayoutBuilder(
        builder: (context, c) {
          final twoCols = c.maxWidth >= 380;
          final itemW = twoCols ? (c.maxWidth - 8) / 2 : c.maxWidth;
          return Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final (name, plays) in list)
                SizedBox(
                  width: itemW,
                  child: _ArtistStatPill(
                    name: name,
                    plays: plays,
                    avatarUrl: _artistAvatars[name],
                    onTap: () {
                      tick();
                      widget.nav.openArtistView(name);
                    },
                    emptyIconColor: cs.onSurfaceVariant,
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  // ── Right Column B: Комментарии (.pf-wall)
  Widget _buildCommentsSection(BuildContext context, _ProfileBundle b) {
    final cs = Theme.of(context).colorScheme;
    final p = b.profile;
    final commentKey = p.handle.isNotEmpty ? p.handle : _cleanHandle;
    final showInput = (b.isOwn || p.canComment) && !p.commentsClosed;

    return ListenableBuilder(
      listenable: optimisticChanges,
      builder: (context, _) {
        final baseComments = <ProfileComment>[
          ...(p.comments ?? const <ProfileComment>[]),
          ..._extraComments,
        ];
        final comments = withOptimistic(commentKey, baseComments);
        final sendingCount = comments.where((c) => c.id < 0).length;
        final totalCount = p.commentsTotal != null
            ? math.max(comments.length, p.commentsTotal! + sendingCount)
            : comments.length;

        return _sectionCard(
          context,
          header: _sectionHeader(
            context,
            title: tr('Комментарии'),
            count: totalCount,
          ),
          child: p.commentsClosed
              ? Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                  decoration: BoxDecoration(
                    color: _ProfileGlassScope.elevatedSurface(context)
                        .withValues(alpha: 0.5),
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.comments_disabled_rounded,
                        size: 20,
                        color: cs.onSurfaceVariant,
                      ),
                      const SizedBox(width: 10),
                      Text(
                        tr('Комментарии закрыты'),
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (showInput) ...[
                      Row(
                        children: [
                          Expanded(
                            child: SizedBox(
                              height: 44,
                              child: TextField(
                                controller: _commentCtrl,
                                focusNode: _commentFocus,
                                maxLength: 500,
                                textInputAction: TextInputAction.send,
                                onChanged: (_) => setState(() {}),
                                onSubmitted: (_) => _submitComment(p),
                                decoration: InputDecoration(
                                  hintText: tr('Написать комментарий…'),
                                  counterText: '',
                                  filled: true,
                                  fillColor:
                                      _ProfileGlassScope.elevatedSurface(context),
                                  contentPadding: const EdgeInsets.symmetric(
                                    horizontal: 18,
                                    vertical: 10,
                                  ),
                                  border: OutlineInputBorder(
                                    borderRadius: BorderRadius.circular(999),
                                    borderSide: BorderSide.none,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 10),
                          SizedBox.square(
                            dimension: 44,
                            child: IconButton.filled(
                              tooltip: tr('Отправить'),
                              onPressed: (_commentCtrl.text.trim().isEmpty ||
                                      _postingComment)
                                  ? null
                                  : () => _submitComment(p),
                              icon: _postingComment
                                  ? const SizedBox.square(
                                      dimension: 18,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : const Icon(Icons.send_rounded, size: 19),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (comments.isEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 2,
                          vertical: 4,
                        ),
                        child: Text(
                          tr('Пока нет комментариев — напишите первым'),
                          style: TextStyle(
                            fontSize: 13,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      )
                    else
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 300),
                        child: ListView.separated(
                          shrinkWrap: true,
                          itemCount: comments.length,
                          separatorBuilder: (_, _) => Divider(
                            height: 1,
                            color: cs.onSurface.withValues(alpha: 0.07),
                          ),
                          itemBuilder: (context, idx) => _buildCommentRow(
                            context,
                            comments[idx],
                          ),
                        ),
                      ),
                    if (p.commentsTotal != null &&
                        p.commentsTotal! + sendingCount > comments.length) ...[
                      const SizedBox(height: 8),
                      Align(
                        alignment: Alignment.center,
                        child: TextButton(
                          onPressed: _loadingMoreComments
                              ? null
                              : () => _loadMoreComments(p),
                          child: _loadingMoreComments
                              ? const SizedBox.square(
                                  dimension: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : Text(
                                  tr('Показать ещё ({n})').replaceAll(
                                    '{n}',
                                    '${p.commentsTotal! + sendingCount - comments.length}',
                                  ),
                                ),
                        ),
                      ),
                    ],
                  ],
                ),
        );
      },
    );
  }

  Widget _buildCommentRow(BuildContext context, ProfileComment c) {
    final cs = Theme.of(context).colorScheme;
    final ch = c.author.handle;
    final canOpenAuthor = ch.isNotEmpty;
    final letter = (c.author.name.isEmpty ? '?' : c.author.name)
        .characters
        .first
        .toUpperCase();

    void openAuthor() {
      if (!canOpenAuthor) return;
      tick();
      widget.nav.openUserProfileView(ch);
    }

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 2),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          MouseRegion(
            cursor: canOpenAuthor
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            child: GestureDetector(
              onTap: canOpenAuthor ? openAuthor : null,
              child: _ProfileCircleAvatar(
                url: c.author.avatarUrl,
                size: 38,
                letter: letter,
              ),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    MouseRegion(
                      cursor: canOpenAuthor
                          ? SystemMouseCursors.click
                          : SystemMouseCursors.basic,
                      child: GestureDetector(
                        onTap: canOpenAuthor ? openAuthor : null,
                        child: Text(
                          c.author.name.isEmpty ? 'Poly Music' : c.author.name,
                          style: const TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w800,
                          ),
                        ),
                      ),
                    ),
                    if (c.author.tester) const BetaBadge(compact: true),
                    Text(
                      c.id < 0 ? tr('отправляется…') : relTime(c.at),
                      style: TextStyle(
                        fontSize: 12,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  c.text,
                  style: const TextStyle(fontSize: 13.5, height: 1.4),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          InkWell(
            borderRadius: BorderRadius.circular(999),
            onTap: c.id < 0
                ? null
                : () {
                    tick();
                    unawaited(toggleCommentLike(context, c, !c.liked));
                  },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    c.liked
                        ? Icons.favorite_rounded
                        : Icons.favorite_border_rounded,
                    size: 16,
                    color: c.liked ? cs.primary : cs.onSurfaceVariant,
                  ),
                  if (c.likes > 0) ...[
                    const SizedBox(width: 4),
                    Text(
                      '${c.likes}',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: c.liked ? cs.primary : cs.onSurfaceVariant,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          if (c.canDelete && c.id > 0)
            IconButton(
              visualDensity: VisualDensity.compact,
              tooltip: tr('Удалить'),
              onPressed: () async {
                final ok = await deleteProfileComment(context, c);
                if (ok && mounted) {
                  await _loadProfile(refresh: true, silent: true);
                }
              },
              icon: Icon(
                Icons.close_rounded,
                size: 17,
                color: cs.onSurfaceVariant,
              ),
            ),
        ],
      ),
    );
  }

  // ─────────────────────────────────── 3. Full-width Bento Stats (.tiles)
  bool _hasStatsSection(_ProfileBundle b) => b.isOwn || b.profile.stats != null;

  String _formatHoursMinutes(double hours) {
    final totalMin = (hours * 60).floor();
    if (totalMin < 1) return '—';
    final h = totalMin ~/ 60;
    final m = totalMin % 60;
    if (appLang.value == 'en') {
      return h > 0 ? '${h}h ${m}m' : '${m}m';
    }
    return h > 0 ? '$h ч $m мин' : '$m мин';
  }

  Widget _buildBentoStatsSection(BuildContext context, _ProfileBundle b) {
    final p = b.profile;
    final s = p.stats ?? const ProfileStats(hours: 0, plays: 0);
    final tiles = <Widget>[];

    // 1. Прослушано
    tiles.add(
      _BentoStatCard(
        icon: Icons.headphones_rounded,
        label: tr('Прослушано'),
        value: '${s.plays}',
        subtitle: tr('всего прослушиваний'),
      ),
    );

    // 2. Любимый артист
    final topA = s.topArtists.firstOrNull;
    final topName = topA?.$1 ?? '—';
    final topCount = topA?.$2 ?? 0;
    if (b.isOwn || topA != null) {
      tiles.add(
        _BentoStatCard(
          icon: Icons.star_rounded,
          label: tr('Любимый артист'),
          value: topName,
          subtitle:
              '$topCount ${plural(topCount, 'прослушивание', 'прослушивания', 'прослушиваний', 'play', 'plays')}',
          onTap: topA == null
              ? null
              : () {
                  tick();
                  widget.nav.openArtistView(topName);
                },
        ),
      );
    }

    // 3. Время суток (4 vertical mini bars: Ночь / Утро / День / Вечер)
    final dpRaw = b.dayParts ?? s.dayParts;
    if (b.isOwn || (dpRaw != null && dpRaw.length == 4)) {
      final parts = (dpRaw != null && dpRaw.length == 4)
          ? dpRaw
          : const [0.0, 0.0, 0.0, 0.0];
      final maxDp = parts.fold<double>(0, math.max);
      var peakIdx = 0;
      for (var i = 1; i < 4; i++) {
        if (parts[i] > parts[peakIdx]) peakIdx = i;
      }
      final dpNames = [tr('Ночь'), tr('Утро'), tr('День'), tr('Вечер')];
      final dpName = maxDp > 0 ? dpNames[peakIdx] : '—';
      final dpFracs = [
        for (final v in parts) maxDp > 0 ? (v / maxDp).clamp(0.0, 1.0) : 0.0,
      ];
      tiles.add(
        _BentoStatCard(
          icon: Icons.schedule_rounded,
          label: tr('Время суток'),
          value: dpName,
          subtitle: tr('пик по прослушиваниям'),
          bars: dpFracs,
          barTooltips: dpNames,
        ),
      );
    }

    // 4. Неделя (7 daily vertical mini bars)
    final wkHours = b.weekData?.days ?? s.weekHours;
    if (b.isOwn || (wkHours != null && wkHours.length == 7)) {
      final days = (wkHours != null && wkHours.length == 7)
          ? wkHours
          : const [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0];
      final sumH = days.fold<double>(0, (a, c) => a + c);
      final maxDay = days.fold<double>(0, math.max);
      final wkFracs = [
        for (final v in days) maxDay > 0 ? (v / maxDay).clamp(0.0, 1.0) : 0.0,
      ];
      tiles.add(
        _BentoStatCard(
          icon: Icons.calendar_month_rounded,
          label: tr('Неделя'),
          value: _formatHoursMinutes(sumH),
          subtitle: tr('за 7 дней'),
          bars: wkFracs,
          onTap: b.isOwn
              ? () {
                  tick();
                  widget.nav.selectTab(DesktopNavTab.week);
                }
              : null,
        ),
      );
    }

    // 5. Медиатека (tracks & playlists count)
    if (b.isOwn || s.tracksInLibrary != null || p.playlists != null) {
      final libCount = s.tracksInLibrary ??
          (b.favorites.length +
              b.playlists.fold<int>(0, (acc, pl) => acc + pl.tracks.length));
      final plCount = p.playlists?.length ?? b.playlists.length;
      tiles.add(
        _BentoStatCard(
          icon: Icons.library_music_rounded,
          label: tr('Медиатека'),
          value:
              '$libCount ${plural(libCount, 'трек', 'трека', 'треков', 'track', 'tracks')}',
          subtitle:
              '$plCount ${plural(plCount, 'плейлист', 'плейлиста', 'плейлистов', 'playlist', 'playlists')}',
          onTap: b.isOwn
              ? () {
                  tick();
                  widget.nav.selectTab(DesktopNavTab.library);
                }
              : null,
        ),
      );
    }

    if (tiles.isEmpty) return const SizedBox.shrink();

    final grid = LayoutBuilder(
      builder: (context, c) {
        final w = c.maxWidth;
        final cols = w >= 1040
            ? math.min(5, tiles.length)
            : (w >= 680 ? math.min(3, tiles.length) : (w >= 400 ? 2 : 1));
        final rows = <Widget>[];
        for (var i = 0; i < tiles.length; i += cols) {
          final slice = tiles.sublist(i, math.min(i + cols, tiles.length));
          if (i > 0) rows.add(const SizedBox(height: 12));
          rows.add(
            IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var j = 0; j < cols; j++) ...[
                    if (j > 0) const SizedBox(width: 12),
                    if (j < slice.length)
                      Expanded(child: slice[j])
                    else
                      const Expanded(child: SizedBox.shrink()),
                  ],
                ],
              ),
            ),
          );
        }
        return Column(children: rows);
      },
    );

    if (!b.isOwn) {
      return _sectionCard(
        context,
        header: _sectionHeader(context, title: tr('Статистика')),
        child: grid,
      );
    }
    return grid;
  }

  // ─────────────────────────────────── 4. Full-width Плейлисты (.pf-pgrid)
  bool _hasPlaylistsSection(_ProfileBundle b) =>
      b.isOwn || (b.profile.playlists != null && b.profile.playlists!.isNotEmpty);

  Widget _buildPlaylistsSection(BuildContext context, _ProfileBundle b) {
    final p = b.profile;
    final cards = <Widget>[];

    if (b.isOwn) {
      final byId = {for (final pl in b.playlists) pl.id: pl};
      final ids = b.orderedTileIds.isNotEmpty
          ? b.orderedTileIds
          : <String>[favTileId, for (final pl in b.playlists) pl.id];

      for (final id in ids) {
        if (id == favTileId) {
          cards.add(
            _ProfilePlaylistCard(
              title: tr('Любимое'),
              subtitle: tracksWord(b.favorites.length),
              cover: favTileCoverWidget(context),
              canPlay: b.favorites.isNotEmpty,
              onTap: () {
                tick();
                widget.nav.selectTab(DesktopNavTab.favorites);
              },
              onPlay: () {
                if (b.favorites.isEmpty) return;
                tick();
                try {
                  audio.playList(b.favorites, 0, shuffle: false);
                } catch (_) {}
              },
            ),
          );
        } else {
          final pl = byId[id];
          if (pl == null) continue;
          cards.add(
            _ProfilePlaylistCard(
              title: pl.name,
              subtitle: tracksWord(pl.tracks.length),
              cover: playlistCoverWidget(context, pl),
              canPlay: pl.tracks.isNotEmpty,
              onTap: () {
                tick();
                widget.nav.openPlaylist(pl.id);
              },
              onPlay: () {
                if (pl.tracks.isEmpty) return;
                tick();
                try {
                  audio.playList(pl.tracks, 0, shuffle: false);
                } catch (_) {}
              },
            ),
          );
        }
      }
    } else {
      for (final pl in p.playlists ?? const <ProfilePlaylist>[]) {
        cards.add(
          _ProfilePlaylistCard(
            title: pl.name,
            subtitle: tracksWord(pl.trackCount),
            cover: _VisitorPlaylistCover(artworks: pl.artworks),
            canPlay: false,
            onTap: () {
              tick();
              final code = pl.shareCode;
              if (code != null && code.isNotEmpty) {
                widget.nav.openSharedPlaylistView(code);
              } else {
                _snack(
                  tr('Этот плейлист пока не опубликован — пусть владелец откроет свой профиль'),
                );
              }
            },
          ),
        );
      }
    }

    return _sectionCard(
      context,
      header: _sectionHeader(
        context,
        title: tr('Плейлисты'),
        trailing: b.isOwn
            ? IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: tr('Новый плейлист'),
                onPressed: () => unawaited(newPlaylistDialog(context)),
                icon: const Icon(Icons.add_rounded, size: 20),
              )
            : null,
      ),
      child: LayoutBuilder(
        builder: (context, c) {
          final textAllow = MediaQuery.textScalerOf(context).scale(42.0) + 12.0;
          final cols = (c.maxWidth / 164).floor().clamp(1, 10);
          final tileW = (c.maxWidth - 16.0 * (cols - 1)) / cols;
          final tileH = tileW + textAllow;
          return GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            itemCount: cards.length,
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: cols,
              crossAxisSpacing: 16,
              mainAxisSpacing: 16,
              mainAxisExtent: tileH,
            ),
            itemBuilder: (_, i) => cards[i],
          );
        },
      ),
    );
  }

  Widget _buildJoinedFooter(BuildContext context, DateTime joined) {
    final cs = Theme.of(context).colorScheme;
    final dateStr = appLang.value == 'ru'
        ? '${const [
            'января',
            'февраля',
            'марта',
            'апреля',
            'мая',
            'июня',
            'июля',
            'августа',
            'сентября',
            'октября',
            'ноября',
            'декабря',
          ][joined.month - 1]} ${joined.year}'
        : '${const [
            'January',
            'February',
            'March',
            'April',
            'May',
            'June',
            'July',
            'August',
            'September',
            'October',
            'November',
            'December',
          ][joined.month - 1]} ${joined.year}';
    return Center(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.cake_rounded, size: 15, color: cs.outline),
          const SizedBox(width: 7),
          Text(
            tr('В Poly Music с {date}').replaceAll('{date}', dateStr),
            style: TextStyle(fontSize: 12.5, color: cs.outline),
          ),
        ],
      ),
    );
  }
}

// ─────────────────────────────────── Small UI Components

class _CounterPill extends StatelessWidget {
  const _CounterPill({
    required this.count,
    required this.label,
    required this.onTap,
  });

  final int count;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: '$count ',
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                  color: cs.onSurface,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              TextSpan(
                text: label,
                style: TextStyle(
                  fontSize: 13.5,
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

class _ShowcaseHeroCard extends StatefulWidget {
  const _ShowcaseHeroCard({
    required this.track,
    required this.solo,
    required this.inTest,
    required this.isCurrent,
    required this.isPlaying,
    required this.isLiked,
    required this.onPlay,
    required this.onToggleLike,
    required this.onArtistTap,
    required this.onMenu,
  });

  final ProfileTrack track;
  final bool solo;
  final bool inTest;
  final bool isCurrent;
  final bool isPlaying;
  final bool isLiked;
  final VoidCallback onPlay;
  final VoidCallback onToggleLike;
  final VoidCallback onArtistTap;
  final VoidCallback onMenu;

  @override
  State<_ShowcaseHeroCard> createState() => _ShowcaseHeroCardState();
}

class _ShowcaseHeroCardState extends State<_ShowcaseHeroCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = widget.track;
    final art = t.artwork;
    final coverSize = widget.solo ? 104.0 : 88.0;
    final surface = _ProfileGlassScope.elevatedSurface(context);
    final bgColor = widget.isCurrent
        ? Color.alphaBlend(cs.primary.withValues(alpha: 0.10), surface)
        : surface;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onPlay,
        onSecondaryTap: widget.onMenu,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          padding: EdgeInsets.symmetric(
            horizontal: widget.solo ? 18 : 14,
            vertical: widget.solo ? 16 : 14,
          ),
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.circular(22),
            border: Border.all(
              color: widget.isCurrent
                  ? cs.primary.withValues(alpha: 0.65)
                  : cs.onSurface.withValues(alpha: _hovered ? 0.14 : 0.08),
              width: widget.isCurrent ? 1.5 : 1.0,
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              _TrackCoverThumb(
                url: art,
                size: coverSize,
                borderRadius: 16,
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      height: 22,
                      padding: const EdgeInsets.symmetric(horizontal: 9),
                      decoration: BoxDecoration(
                        color: widget.isCurrent
                            ? cs.primary
                            : cs.primaryContainer.withValues(alpha: 0.7),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            widget.isCurrent
                                ? Icons.graphic_eq_rounded
                                : Icons.push_pin_rounded,
                            size: 13,
                            color: widget.isCurrent ? cs.onPrimary : cs.primary,
                          ),
                          const SizedBox(width: 5),
                          Text(
                            widget.isCurrent
                                ? tr('Сейчас играет')
                                : tr('Главный трек'),
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              color: widget.isCurrent ? cs.onPrimary : cs.primary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      t.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: widget.solo ? 19 : 17,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.25,
                        height: 1.2,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Row(
                      children: [
                        Flexible(
                          child: InkWell(
                            onTap: widget.onArtistTap,
                            child: Text(
                              t.artist.isEmpty ? tr('Неизвестный') : t.artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                        if (t.durationSec > 0) ...[
                          Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 7),
                            child: Container(
                              width: 3,
                              height: 3,
                              decoration: BoxDecoration(
                                color: cs.outline,
                                shape: BoxShape.circle,
                              ),
                            ),
                          ),
                          Text(
                            _fmtDur(t.durationSec),
                            style: TextStyle(
                              fontSize: 12.5,
                              color: cs.onSurfaceVariant,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                        ],
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  SizedBox(
                    width: 36,
                    height: 36,
                    child: Opacity(
                      opacity: (_hovered || widget.isLiked) ? 1.0 : 0.0,
                      child: IgnorePointer(
                        ignoring: !(_hovered || widget.isLiked),
                        child: IconButton(
                          style: IconButton.styleFrom(
                            fixedSize: const Size.square(34),
                            minimumSize: const Size.square(34),
                            padding: EdgeInsets.zero,
                          ),
                          tooltip: widget.isLiked
                              ? tr('Убрать из любимых')
                              : tr('В любимые'),
                          onPressed: widget.onToggleLike,
                          icon: Icon(
                            widget.isLiked
                                ? Icons.favorite_rounded
                                : Icons.favorite_border_rounded,
                            size: 19,
                            color: widget.isLiked
                                ? cs.primary
                                : cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 36,
                    height: 36,
                    child: IconButton(
                      style: IconButton.styleFrom(
                        fixedSize: const Size.square(34),
                        minimumSize: const Size.square(34),
                        padding: EdgeInsets.zero,
                      ),
                      tooltip: tr('Ещё'),
                      onPressed: widget.onMenu,
                      icon: Icon(
                        Icons.more_horiz_rounded,
                        size: 20,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  AnimatedScale(
                    scale: _hovered ? 1.06 : 1.0,
                    duration: const Duration(milliseconds: 140),
                    child: Material(
                      color: cs.primary,
                      shape: const CircleBorder(),
                      elevation: 0,
                      child: InkWell(
                        customBorder: const CircleBorder(),
                        onTap: widget.onPlay,
                        child: SizedBox.square(
                          dimension: 42,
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
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ShowcaseRankRow extends StatefulWidget {
  const _ShowcaseRankRow({
    required this.rank,
    required this.track,
    required this.isCurrent,
    required this.isPlaying,
    required this.isLiked,
    required this.onPlay,
    required this.onToggleLike,
    required this.onArtistTap,
    required this.onMenu,
  });

  final int rank;
  final ProfileTrack track;
  final bool isCurrent;
  final bool isPlaying;
  final bool isLiked;
  final VoidCallback onPlay;
  final VoidCallback onToggleLike;
  final VoidCallback onArtistTap;
  final VoidCallback onMenu;

  @override
  State<_ShowcaseRankRow> createState() => _ShowcaseRankRowState();
}

class _ShowcaseRankRowState extends State<_ShowcaseRankRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = widget.track;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Material(
        color: widget.isCurrent
            ? cs.primaryContainer.withValues(alpha: 0.42)
            : (_hovered
                ? cs.onSurface.withValues(alpha: 0.08)
                : _ProfileGlassScope.elevatedSurface(context).withValues(alpha: 0.6)),
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: widget.onPlay,
          onSecondaryTap: widget.onMenu,
          child: Container(
            constraints: const BoxConstraints(minHeight: 58),
            padding: const EdgeInsets.fromLTRB(10, 6, 12, 6),
            decoration: widget.isCurrent
                ? BoxDecoration(
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(
                      color: cs.primary.withValues(alpha: 0.45),
                    ),
                  )
                : null,
            child: Row(
              children: [
                SizedBox(
                  width: 24,
                  child: Center(
                    child: widget.isCurrent
                        ? Icon(
                            widget.isPlaying
                                ? Icons.graphic_eq_rounded
                                : Icons.play_arrow_rounded,
                            size: 16,
                            color: cs.primary,
                          )
                        : (_hovered
                            ? Icon(
                                Icons.play_arrow_rounded,
                                size: 17,
                                color: cs.onSurface,
                              )
                            : Text(
                                '${widget.rank}',
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                  color: cs.outline,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              )),
                  ),
                ),
                const SizedBox(width: 10),
                _TrackCoverThumb(
                  url: t.artwork,
                  size: 44,
                  borderRadius: 11,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        t.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: widget.isCurrent ? cs.primary : cs.onSurface,
                        ),
                      ),
                      const SizedBox(height: 1),
                      InkWell(
                        onTap: widget.onArtistTap,
                        child: Text(
                          t.artist.isEmpty ? tr('Неизвестный') : t.artist,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                SizedBox(
                  width: 38,
                  child: Opacity(
                    opacity: (widget.isLiked || _hovered) ? 1.0 : 0.0,
                    child: IgnorePointer(
                      ignoring: !(widget.isLiked || _hovered),
                      child: IconButton(
                        style: IconButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          fixedSize: const Size.square(34),
                          minimumSize: const Size.square(34),
                          padding: EdgeInsets.zero,
                        ),
                        tooltip: widget.isLiked
                            ? tr('Убрать из любимых')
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
                ),
                SizedBox(
                  width: 48,
                  child: Text(
                    t.durationSec > 0 ? _fmtDur(t.durationSec) : '',
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontSize: 12.5,
                      color: widget.isCurrent ? cs.primary : cs.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                SizedBox(
                  width: 34,
                  child: Opacity(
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
    );
  }
}

class _ShowcaseAddSlot extends StatefulWidget {
  const _ShowcaseAddSlot({
    required this.currentCount,
    required this.maxCount,
    required this.onTap,
  });

  final int currentCount;
  final int maxCount;
  final VoidCallback onTap;

  @override
  State<_ShowcaseAddSlot> createState() => _ShowcaseAddSlotState();
}

class _ShowcaseAddSlotState extends State<_ShowcaseAddSlot> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: widget.onTap,
        child: CustomPaint(
          painter: _DashedBorderPainter(
            color: _hovered
                ? cs.primary
                : cs.onSurface.withValues(alpha: 0.18),
            radius: 16,
          ),
          child: Container(
            height: 44,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              color: _hovered
                  ? cs.primary.withValues(alpha: 0.08)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Row(
              children: [
                Icon(
                  Icons.add_rounded,
                  size: 18,
                  color: _hovered ? cs.onSurface : cs.onSurfaceVariant,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    tr('Добавить треки'),
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: _hovered ? cs.onSurface : cs.onSurfaceVariant,
                    ),
                  ),
                ),
                Text(
                  '${widget.currentCount} / ${widget.maxCount}',
                  style: TextStyle(
                    fontSize: 12,
                    color: cs.onSurfaceVariant.withValues(alpha: 0.78),
                    fontFeatures: const [FontFeature.tabularFigures()],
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

class _DashedBorderPainter extends CustomPainter {
  const _DashedBorderPainter({required this.color, required this.radius});
  final Color color;
  final double radius;

  @override
  void paint(Canvas canvas, Size size) {
    final rrect = RRect.fromRectAndRadius(
      Offset.zero & size,
      Radius.circular(radius),
    );
    final path = Path()..addRRect(rrect);
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1;
    const dash = 5.0;
    const gap = 4.0;
    for (final metric in path.computeMetrics()) {
      var dist = 0.0;
      while (dist < metric.length) {
        final end = math.min(dist + dash, metric.length);
        canvas.drawPath(metric.extractPath(dist, end), paint);
        dist += dash + gap;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _DashedBorderPainter old) =>
      old.color != color || old.radius != radius;
}

class _ArtistStatPill extends StatefulWidget {
  const _ArtistStatPill({
    required this.name,
    required this.plays,
    required this.avatarUrl,
    required this.onTap,
    required this.emptyIconColor,
  });

  final String name;
  final int plays;
  final String? avatarUrl;
  final VoidCallback onTap;
  final Color emptyIconColor;

  @override
  State<_ArtistStatPill> createState() => _ArtistStatPillState();
}

class _ArtistStatPillState extends State<_ArtistStatPill> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final letter =
        (widget.name.isEmpty ? '?' : widget.name).characters.first.toUpperCase();
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Material(
        color: _hovered
            ? DesktopTokens.s4.withValues(alpha: 0.85)
            : _ProfileGlassScope.elevatedSurface(context).withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(16),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: widget.onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              children: [
                _ProfileCircleAvatar(
                  url: widget.avatarUrl,
                  size: 42,
                  letter: letter,
                  fallbackBg: DesktopTokens.s2,
                  fallbackFg: widget.emptyIconColor,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        widget.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 1),
                      Text(
                        '${widget.plays} ${plural(widget.plays, 'прослушивание', 'прослушивания', 'прослушиваний', 'play', 'plays')}',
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
        ),
      ),
    );
  }
}

class _BentoStatCard extends StatefulWidget {
  const _BentoStatCard({
    required this.icon,
    required this.label,
    required this.value,
    required this.subtitle,
    this.bars,
    this.barTooltips,
    this.onTap,
  });

  final IconData icon;
  final String label;
  final String value;
  final String subtitle;
  final List<double>? bars;
  final List<String>? barTooltips;
  final VoidCallback? onTap;

  @override
  State<_BentoStatCard> createState() => _BentoStatCardState();
}

class _BentoStatCardState extends State<_BentoStatCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bList = widget.bars;
    final maxFrac = bList == null || bList.isEmpty
        ? 0.0
        : bList.fold<double>(0, math.max);

    final content = Container(
      padding: const EdgeInsets.fromLTRB(18, 16, 18, 16),
      decoration: BoxDecoration(
        color: _hovered && widget.onTap != null
            ? _ProfileGlassScope.elevatedSurface(context)
            : _ProfileGlassScope.cardSurface(context),
        borderRadius: BorderRadius.circular(24),
        border: _ProfileGlassScope.panelBorder(context),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(widget.icon, size: 16, color: cs.onSurfaceVariant),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  widget.label.toUpperCase(),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    letterSpacing: 0.9,
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            widget.value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 24,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.4,
            ),
          ),
          const SizedBox(height: 2),
          Text(
            widget.subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
          ),
          if (bList != null && bList.isNotEmpty) ...[
            const Spacer(),
            const SizedBox(height: 10),
            SizedBox(
              height: 46,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  for (var i = 0; i < bList.length; i++) ...[
                    if (i > 0) const SizedBox(width: 4),
                    Expanded(
                      child: () {
                        final isPeak = maxFrac > 0 && (bList[i] - maxFrac).abs() < 1e-4;
                        final h = math.max(4.0, bList[i] * 46.0);
                        final bar = Container(
                          height: h,
                          decoration: BoxDecoration(
                            color: isPeak ? cs.primary : cs.primaryContainer,
                            borderRadius: const BorderRadius.vertical(
                              top: Radius.circular(4),
                              bottom: Radius.circular(2),
                            ),
                          ),
                        );
                        final tip = (widget.barTooltips != null &&
                                i < widget.barTooltips!.length)
                            ? widget.barTooltips![i]
                            : null;
                        return tip != null ? Tooltip(message: tip, child: bar) : bar;
                      }(),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ],
      ),
    );

    if (widget.onTap == null) return content;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(onTap: widget.onTap, child: content),
    );
  }
}

class _ProfilePlaylistCard extends StatefulWidget {
  const _ProfilePlaylistCard({
    required this.title,
    required this.subtitle,
    required this.cover,
    required this.canPlay,
    required this.onTap,
    this.onPlay,
  });

  final String title;
  final String subtitle;
  final Widget cover;
  final bool canPlay;
  final VoidCallback onTap;
  final VoidCallback? onPlay;

  @override
  State<_ProfilePlaylistCard> createState() => _ProfilePlaylistCardState();
}

class _ProfilePlaylistCardState extends State<_ProfilePlaylistCard> {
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
        child: AnimatedSlide(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
          offset: _hovered ? const Offset(0, -0.015) : Offset.zero,
          child: RepaintBoundary(
            child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              AspectRatio(
                aspectRatio: 1,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    Container(
                      decoration: BoxDecoration(
                        color: DesktopTokens.s3,
                        borderRadius: BorderRadius.circular(20),
                      ),
                      foregroundDecoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(20),
                        border: Border.all(
                          color: Colors.white.withValues(alpha: 0.08),
                          width: 1.0,
                        ),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Padding(
                        padding: const EdgeInsets.all(0.5),
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(19.5),
                          child: SizedBox.expand(child: widget.cover),
                        ),
                      ),
                    ),
                    if (widget.canPlay && widget.onPlay != null)
                      Positioned(
                        right: 8,
                        bottom: 8,
                        child: AnimatedOpacity(
                          duration: const Duration(milliseconds: 140),
                          opacity: _hovered ? 1.0 : 0.0,
                          child: IgnorePointer(
                            ignoring: !_hovered,
                            child: Material(
                              color: cs.primary,
                              elevation: 4,
                              shape: const CircleBorder(),
                              child: InkWell(
                                customBorder: const CircleBorder(),
                                onTap: widget.onPlay,
                                child: SizedBox.square(
                                  dimension: 40,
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
              const SizedBox(height: 8),
              Text(
                widget.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 1),
              Text(
                widget.subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
              ),
            ],
          ),
          ),
        ),
      ),
    );
  }
}

class _VisitorPlaylistCover extends StatelessWidget {
  const _VisitorPlaylistCover({required this.artworks});
  final List<String> artworks;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (artworks.isEmpty) {
      return ColoredBox(
        color: DesktopTokens.s3,
        child: Center(
          child: Icon(
            Icons.queue_music_rounded,
            size: 40,
            color: cs.onSurfaceVariant,
          ),
        ),
      );
    }
    if (artworks.length >= 4) {
      return Column(
        children: [
          Expanded(
            child: Row(
              children: [
                Expanded(child: SizedBox.expand(child: artImage(artworks[0]))),
                Expanded(child: SizedBox.expand(child: artImage(artworks[1]))),
              ],
            ),
          ),
          Expanded(
            child: Row(
              children: [
                Expanded(child: SizedBox.expand(child: artImage(artworks[2]))),
                Expanded(child: SizedBox.expand(child: artImage(artworks[3]))),
              ],
            ),
          ),
        ],
      );
    }
    return SizedBox.expand(child: artImage(artworks.first));
  }
}

class _ProfileCircleAvatar extends StatelessWidget {
  const _ProfileCircleAvatar({
    required this.url,
    required this.size,
    required this.letter,
    this.fallbackBg,
    this.fallbackFg,
    this.borderColor,
    this.borderWidth = 1.0,
  });

  final String? url;
  final double size;
  final String letter;
  final Color? fallbackBg;
  final Color? fallbackFg;
  final Color? borderColor;
  final double borderWidth;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final hasArt = url != null && url!.isNotEmpty;
    final bg = fallbackBg ?? cs.primaryContainer;
    final fg = fallbackFg ?? cs.onPrimaryContainer;
    final letterBox = ColoredBox(
      color: bg,
      child: Center(
        child: Text(
          letter,
          style: TextStyle(
            fontSize: size * 0.37,
            fontWeight: FontWeight.w700,
            color: fg,
          ),
        ),
      ),
    );

    return SizedBox.square(
      dimension: size,
      child: Container(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: hasArt ? DesktopTokens.s3 : bg,
        ),
        foregroundDecoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(
            color: borderColor ?? Colors.white.withValues(alpha: 0.08),
            width: borderWidth,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: EdgeInsets.all(math.max(0.0, borderWidth - 0.5)),
          child: ClipOval(
            child: hasArt
                ? SizedBox.expand(
                    child: Image(
                      image: artProvider(url!, size: size),
                      fit: BoxFit.cover,
                      gaplessPlayback: true,
                      errorBuilder: (_, _, _) => letterBox,
                    ),
                  )
                : letterBox,
          ),
        ),
      ),
    );
  }
}

class _TrackCoverThumb extends StatelessWidget {
  const _TrackCoverThumb({
    required this.url,
    required this.size,
    this.borderRadius = 12.0,
  });
  final String? url;
  final double size;
  final double borderRadius;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final hasArt = url != null && url!.isNotEmpty;
    final radius = BorderRadius.circular(borderRadius);
    final fallback = ColoredBox(
      color: DesktopTokens.s3,
      child: Center(
        child: Icon(
          Icons.music_note_rounded,
          size: size * 0.42,
          color: cs.onSurfaceVariant,
        ),
      ),
    );
    return SizedBox.square(
      dimension: size,
      child: Container(
        decoration: BoxDecoration(
          color: DesktopTokens.s3,
          borderRadius: radius,
        ),
        foregroundDecoration: BoxDecoration(
          borderRadius: radius,
          border: Border.all(
            color: Colors.white.withValues(alpha: 0.08),
            width: 1.0,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.all(0.5),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(math.max(0.0, borderRadius - 0.5)),
            child: hasArt
                ? SizedBox.expand(
                    child: Image(
                      image: artProvider(url!, size: size),
                      fit: BoxFit.cover,
                      gaplessPlayback: true,
                      errorBuilder: (_, _, _) => fallback,
                    ),
                  )
                : fallback,
          ),
        ),
      ),
    );
  }
}

ThemeData _opaqueProfileDialogTheme(BuildContext context) =>
    desktopSolidDialogTheme(context);

// ─────────────────────────────────── Dialog 1: Edit Profile

class _EditProfileDialog extends StatefulWidget {
  const _EditProfileDialog({
    required this.initialBio,
    required this.initialBannerUrl,
  });

  final String initialBio;
  final String? initialBannerUrl;

  @override
  State<_EditProfileDialog> createState() => _EditProfileDialogState();
}

class _EditProfileDialogState extends State<_EditProfileDialog> {
  late final TextEditingController _nameCtrl = TextEditingController(
    text: Api.instance.account.value?.displayName ?? '',
  );
  late final TextEditingController _userCtrl = TextEditingController(
    text: Api.instance.account.value?.username ?? '',
  );
  late final TextEditingController _bioCtrl = TextEditingController(
    text: widget.initialBio,
  );

  late String? _bannerUrl = widget.initialBannerUrl;
  bool _uploadingMedia = false;
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _nameCtrl.dispose();
    _userCtrl.dispose();
    _bioCtrl.dispose();
    super.dispose();
  }

  Future<void> _pickAvatar() async {
    setState(() {
      _uploadingMedia = true;
      _error = null;
    });
    VoidCallback? undo;
    try {
      List<int> bytes;
      if (kIsWeb) {
        final res = await FilePicker.pickFiles(type: FileType.image);
        if (!mounted || res.isEmpty) return;
        bytes = await res.first.readAsBytes();
      } else {
        final path = await pickAndCrop(
          context,
          shape: CropShape.circle,
          maxWidth: 512,
          maxHeight: 512,
        );
        if (!mounted || path == null) return;
        bytes = await File(path).readAsBytes();
        undo = Api.instance.showAvatarNow(Uri.file(path).toString());
      }
      await Api.instance.uploadAvatar(bytes);
      profileVersion.value++;
    } on ApiException catch (e) {
      undo?.call();
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      undo?.call();
      if (mounted) setState(() => _error = tr('Не получилось открыть картинку'));
    } finally {
      if (mounted) setState(() => _uploadingMedia = false);
    }
  }

  Future<void> _removeAvatar() async {
    final ok = await showPolyConfirmDialog(
      context,
      title: tr('Убрать фото профиля?'),
      message: tr('Текущий аватар будет удалён.'),
    );
    if (!ok || !mounted) return;
    setState(() {
      _uploadingMedia = true;
      _error = null;
    });
    final undo = Api.instance.showAvatarNow(null);
    try {
      await Api.instance.removeAvatar();
      profileVersion.value++;
    } on ApiException catch (e) {
      undo();
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      undo();
      if (mounted) setState(() => _error = tr('Не получилось — проверь интернет'));
    } finally {
      if (mounted) setState(() => _uploadingMedia = false);
    }
  }

  Future<void> _pickBanner() async {
    setState(() {
      _uploadingMedia = true;
      _error = null;
    });
    String? oldKey;
    String? freshFile;
    try {
      oldKey = await getSetting(key: _bannerKey).catchError((_) => null);
      if (!mounted) return;
      if (kIsWeb) {
        final res = await FilePicker.pickFiles(type: FileType.image);
        if (!mounted || res.isEmpty) return;
        final bytes = await res.first.readAsBytes();
        await Api.instance.uploadBanner(bytes);
      } else {
        final path = await pickAndCrop(
          context,
          shape: CropShape.rect,
          aspectRatio: 3,
          maxWidth: 1024,
          maxHeight: 1024,
        );
        if (!mounted || path == null) return;
        final bytes = await File(path).readAsBytes();
        final dir = await getApplicationSupportDirectory();
        freshFile =
            '${dir.path}/banner_${DateTime.now().millisecondsSinceEpoch}.jpg';
        await File(path).copy(freshFile);
        await setSetting(key: _bannerKey, value: freshFile);
        if (mounted) setState(() => _bannerUrl = Uri.file(freshFile!).toString());
        await Api.instance.uploadBanner(bytes);
      }
      profileVersion.value++;
      if (!kIsWeb &&
          oldKey != null &&
          oldKey.isNotEmpty &&
          oldKey != _bannerRemoved) {
        try {
          final supportDir = (await getApplicationSupportDirectory()).path;
          final f = File(oldKey);
          if (f.parent.path == supportDir &&
              f.uri.pathSegments.last.startsWith('banner_')) {
            await f.delete();
          }
        } catch (_) {}
      }
    } on ApiException catch (e) {
      await setSetting(key: _bannerKey, value: oldKey ?? '').catchError((_) {});
      if (freshFile != null) {
        try {
          await File(freshFile).delete();
        } catch (_) {}
      }
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      await setSetting(key: _bannerKey, value: oldKey ?? '').catchError((_) {});
      if (mounted) setState(() => _error = tr('Не получилось открыть картинку'));
    } finally {
      if (mounted) setState(() => _uploadingMedia = false);
    }
  }

  Future<void> _removeBanner() async {
    final ok = await showPolyConfirmDialog(
      context,
      title: tr('Убрать обложку профиля?'),
      message: tr('Текущая обложка профиля будет удалена.'),
    );
    if (!ok || !mounted) return;
    setState(() {
      _uploadingMedia = true;
      _error = null;
    });
    final oldKey = await getSetting(key: _bannerKey).catchError((_) => null);
    try {
      await setSetting(key: _bannerKey, value: _bannerRemoved);
      if (mounted) setState(() => _bannerUrl = null);
      await Api.instance.removeBanner();
      await setSetting(key: _bannerKey, value: '');
      profileVersion.value++;
    } on ApiException catch (e) {
      await setSetting(key: _bannerKey, value: oldKey ?? '').catchError((_) {});
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      await setSetting(key: _bannerKey, value: oldKey ?? '').catchError((_) {});
      if (mounted) setState(() => _error = tr('Не получилось — проверь интернет'));
    } finally {
      if (mounted) setState(() => _uploadingMedia = false);
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final name = _nameCtrl.text.trim();
      final username = _userCtrl.text.trim();
      final bio = _bioCtrl.text.trim();
      await setSetting(key: _bioKey, value: bio).catchError((_) {});

      if (Api.instance.signedIn) {
        final acc = Api.instance.account.value;
        final prevName = (acc?.displayName ?? '').trim();
        final prevUser = (acc?.username ?? '').trim();
        final nextName = (name.isNotEmpty && name != prevName) ? name : null;
        final nextUser =
            (username.isNotEmpty && username != prevUser) ? username : null;
        if (nextName != null || nextUser != null) {
          await Api.instance.updateProfile(
            displayName: nextName,
            username: nextUser,
          );
          await Api.instance.refreshMe().catchError((_) => <String, dynamic>{});
        }
      }
      if (mounted) Navigator.of(context).pop(true);
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) setState(() => _error = tr('Не удалось сохранить'));
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final acc = Api.instance.account.value;
    final avatarUrl = acc?.avatarUrl;
    final hasBanner = _bannerUrl != null && _bannerUrl!.isNotEmpty;
    final hasAvatar = avatarUrl != null && avatarUrl.isNotEmpty;
    final letter =
        (acc?.title.isNotEmpty == true ? acc!.title : '?').characters.first.toUpperCase();

    return Theme(
      data: _opaqueProfileDialogTheme(context),
      child: Dialog(
        backgroundColor: DesktopTokens.dialogSurface(context),
        surfaceTintColor: Colors.transparent,
        shape: DesktopTokens.dialogShape(context),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 22, 24, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        tr('Редактировать профиль'),
                        style: const TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: tr('Закрыть'),
                      onPressed: () => Navigator.of(context).pop(false),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                // .ep-media preview card
                ClipRRect(
                  borderRadius: BorderRadius.circular(20),
                  child: SizedBox(
                    height: 124,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        if (hasBanner)
                          Image(
                            image: artProvider(_bannerUrl!, size: 600),
                            fit: BoxFit.cover,
                            errorBuilder: (_, _, _) =>
                                ColoredBox(color: cs.primaryContainer),
                          )
                        else
                          DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                                colors: [
                                  cs.primaryContainer,
                                  DesktopTokens.s3,
                                ],
                              ),
                            ),
                          ),
                        Positioned(
                          left: 16,
                          bottom: 14,
                          child: Stack(
                            clipBehavior: Clip.none,
                            children: [
                              _ProfileCircleAvatar(
                                url: avatarUrl,
                                size: 72,
                                letter: letter,
                                borderColor: DesktopTokens.s2,
                                borderWidth: 3.0,
                              ),
                            Positioned(
                              right: -4,
                              bottom: -4,
                              child: Material(
                                color: cs.primary,
                                shape: const CircleBorder(),
                                child: InkWell(
                                  customBorder: const CircleBorder(),
                                  onTap: _uploadingMedia ? null : _pickAvatar,
                                  child: SizedBox.square(
                                    dimension: 28,
                                    child: Icon(
                                      Icons.photo_camera_rounded,
                                      size: 16,
                                      color: cs.onPrimary,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Positioned(
                        right: 10,
                        top: 10,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _OverlayMediaBtn(
                              icon: Icons.wallpaper_rounded,
                              label: hasBanner
                                  ? tr('Сменить обложку')
                                  : tr('Добавить обложку'),
                              onTap: _uploadingMedia ? null : _pickBanner,
                            ),
                            if (hasBanner) ...[
                              const SizedBox(width: 6),
                              _OverlayMediaBtn(
                                icon: Icons.delete_outline_rounded,
                                tooltip: tr('Убрать обложку'),
                                onTap: _uploadingMedia ? null : _removeBanner,
                              ),
                            ],
                            if (hasAvatar) ...[
                              const SizedBox(width: 6),
                              _OverlayMediaBtn(
                                icon: Icons.person_off_outlined,
                                tooltip: tr('Убрать аватар'),
                                onTap: _uploadingMedia ? null : _removeAvatar,
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (_uploadingMedia)
                        const ColoredBox(
                          color: Colors.black45,
                          child: Center(child: CircularProgressIndicator()),
                        ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              TextField(
                controller: _nameCtrl,
                decoration: InputDecoration(
                  labelText: tr('Имя'),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _userCtrl,
                decoration: InputDecoration(
                  labelText: tr('Имя пользователя'),
                  prefixText: '@',
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                  suffixIcon: CountryFlagSuffixButton(controller: _userCtrl),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _bioCtrl,
                minLines: 2,
                maxLines: 4,
                maxLength: 300,
                decoration: InputDecoration(
                  labelText: tr('О себе'),
                  hintText: tr('Пара слов о себе и своей музыке'),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                  ),
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 6),
                Text(
                  _error!,
                  style: TextStyle(fontSize: 13, color: cs.error),
                ),
              ],
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _saving
                        ? null
                        : () => Navigator.of(context).pop(false),
                    child: Text(tr('Отмена')),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _saving ? null : _save,
                    child: _saving
                        ? const SizedBox.square(
                            dimension: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Text(tr('Сохранить')),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    ),
    );
  }
}

class _OverlayMediaBtn extends StatelessWidget {
  const _OverlayMediaBtn({
    required this.icon,
    this.label,
    this.tooltip,
    this.onTap,
  });

  final IconData icon;
  final String? label;
  final String? tooltip;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final child = Material(
      color: Colors.black.withValues(alpha: 0.62),
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: label != null ? 12 : 8,
            vertical: 7,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 16, color: Colors.white),
              if (label != null) ...[
                const SizedBox(width: 6),
                Text(
                  label!,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
    return tooltip != null ? Tooltip(message: tooltip!, child: child) : child;
  }
}

// ─────────────────────────────────── Dialog 2: Showcase Picker (favorites + history)

class _ShowcasePickerDialog extends StatefulWidget {
  const _ShowcasePickerDialog({
    required this.initialPicked,
    required this.initialFavorites,
  });

  final List<Track> initialPicked;
  final List<Track> initialFavorites;

  @override
  State<_ShowcasePickerDialog> createState() => _ShowcasePickerDialogState();
}

class _ShowcasePickerDialogState extends State<_ShowcasePickerDialog> {
  final TextEditingController _searchCtrl = TextEditingController();
  late final List<Track> _picked = List.of(widget.initialPicked);
  late List<Track> _pool = List.of(widget.initialFavorites);
  late Set<String> _favKeys = {
    for (final t in widget.initialFavorites) '${t.source}:${t.id}',
  };
  bool _loadingHistory = true;
  int _tab = 0; // 0 = Медиатека, 1 = Глобальный поиск
  String _query = '';
  Timer? _globalDebounce;
  int _globalSeq = 0;
  bool _searchingGlobal = false;
  List<Track> _globalResults = const [];
  String _lastGlobalQuery = '';

  @override
  void initState() {
    super.initState();
    _loadPool();
  }

  @override
  void dispose() {
    _globalDebounce?.cancel();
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
    _globalDebounce?.cancel();
    final q = raw.trim();
    if (q.length < 2) {
      _globalSeq++;
      setState(() {
        _searchingGlobal = false;
        _globalResults = const [];
        _lastGlobalQuery = '';
      });
      return;
    }
    setState(() => _searchingGlobal = true);
    Future<void> run() async {
      final seq = ++_globalSeq;
      final res = await Future.wait<List<Track>>([
        searchIn(query: q, source: 'soundcloud').catchError((_) => <Track>[]),
        searchIn(query: q, source: 'youtube').catchError((_) => <Track>[]),
      ]);
      if (!mounted || seq != _globalSeq) return;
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
        _searchingGlobal = false;
        _globalResults = merged;
        _lastGlobalQuery = q;
      });
    }

    if (immediate) {
      unawaited(run());
    } else {
      _globalDebounce = Timer(const Duration(milliseconds: 320), () {
        unawaited(run());
      });
    }
  }

  Future<void> _loadPool() async {
    List<Track> favs = widget.initialFavorites;
    List<(Track, DateTime)> hist = const [];
    try {
      final res = await Future.wait([
        favorites().catchError((_) => widget.initialFavorites),
        listenHistory().catchError((_) => const <(Track, DateTime)>[]),
      ]);
      favs = res[0] as List<Track>;
      hist = res[1] as List<(Track, DateTime)>;
    } catch (_) {}

    final merged = <Track>[];
    final seen = <String>{};
    for (final t in [...favs, for (final (ht, _) in hist) ht, ..._picked]) {
      final k = '${t.source}:${t.id}';
      if (seen.add(k)) merged.add(t);
    }

    if (!mounted) return;
    setState(() {
      _favKeys = {for (final t in favs) '${t.source}:${t.id}'};
      _pool = merged;
      _loadingHistory = false;
    });
  }

  void _toggleTrack(Track t) {
    final k = '${t.source}:${t.id}';
    final idx = _picked.indexWhere((x) => '${x.source}:${x.id}' == k);
    setState(() {
      if (idx >= 0) {
        _picked.removeAt(idx);
      } else if (_picked.length < showcaseMax) {
        _picked.add(t);
      } else {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(
              tr('В витрине максимум {n} треков')
                  .replaceAll('{n}', '$showcaseMax'),
            ),
          ),
        );
      }
    });
  }

  void _moveUp(int idx) {
    if (idx <= 0 || idx >= _picked.length) return;
    setState(() {
      final tmp = _picked[idx - 1];
      _picked[idx - 1] = _picked[idx];
      _picked[idx] = tmp;
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final qTrim = _query.trim();
    final qLower = qTrim.toLowerCase();
    final isGlobal = _tab == 1;
    final visible = isGlobal
        ? _globalResults
        : (qLower.isEmpty
            ? _pool
            : [
                for (final t in _pool)
                  if ('${t.title} ${t.artist}'.toLowerCase().contains(qLower))
                    t,
              ]);

    return Theme(
      data: _opaqueProfileDialogTheme(context),
      child: Dialog(
        backgroundColor: DesktopTokens.dialogSurface(context),
        surfaceTintColor: Colors.transparent,
        shape: DesktopTokens.dialogShape(context),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560, maxHeight: 700),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(22, 20, 22, 18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        tr('Витрина'),
                        style: const TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: tr('Закрыть'),
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
                Text(
                  tr('До {n} треков. Первый трек становится главной карточкой витрины.')
                      .replaceAll('{n}', '$showcaseMax'),
                  style: TextStyle(fontSize: 13, color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 12),
                // Picked chips summary
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: DesktopTokens.s3,
                    borderRadius: BorderRadius.circular(18),
                  ),
                child: _picked.isEmpty
                    ? Row(
                        children: [
                          Expanded(
                            child: Text(
                              tr('Нажмите на треки ниже по порядку — №1 станет главным треком витрины'),
                              style: TextStyle(
                                fontSize: 12.5,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '0 / $showcaseMax',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w700,
                              color: cs.onSurfaceVariant,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                        ],
                      )
                    : Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Text(
                                '${tr('Закреплено')}: ${_picked.length} / $showcaseMax',
                                style: const TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                              const Spacer(),
                              TextButton(
                                style: TextButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 8,
                                  ),
                                ),
                                onPressed: () => setState(() => _picked.clear()),
                                child: Text(tr('Очистить')),
                              ),
                            ],
                          ),
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (var i = 0; i < _picked.length; i++)
                                Container(
                                  height: 30,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 6,
                                  ),
                                  decoration: BoxDecoration(
                                    color: i == 0
                                        ? cs.primaryContainer
                                        : DesktopTokens.s3,
                                    borderRadius: BorderRadius.circular(999),
                                    border: i == 0
                                        ? Border.all(
                                            color: cs.primary.withValues(
                                              alpha: 0.5,
                                            ),
                                          )
                                        : null,
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Container(
                                        width: 20,
                                        height: 20,
                                        alignment: Alignment.center,
                                        decoration: BoxDecoration(
                                          color: cs.primary,
                                          shape: BoxShape.circle,
                                        ),
                                        child: Text(
                                          '${i + 1}',
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w800,
                                            color: cs.onPrimary,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      ConstrainedBox(
                                        constraints: const BoxConstraints(
                                          maxWidth: 160,
                                        ),
                                        child: Text(
                                          _picked[i].title,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontSize: 12.5,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                      if (i > 0)
                                        InkWell(
                                          borderRadius:
                                              BorderRadius.circular(999),
                                          onTap: () => _moveUp(i),
                                          child: const Padding(
                                            padding: EdgeInsets.all(2),
                                            child: Icon(
                                              Icons.arrow_back_rounded,
                                              size: 14,
                                            ),
                                          ),
                                        ),
                                      InkWell(
                                        borderRadius:
                                            BorderRadius.circular(999),
                                        onTap: () => setState(
                                          () => _picked.removeAt(i),
                                        ),
                                        child: const Padding(
                                          padding: EdgeInsets.all(2),
                                          child: Icon(
                                            Icons.close_rounded,
                                            size: 14,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                            ],
                          ),
                        ],
                      ),
              ),
              const SizedBox(height: 10),
              DesktopSegGlider(
                selectedIndex: _tab,
                count: 2,
                height: 38,
                backgroundColor: DesktopTokens.s3,
                pillColor: cs.primary,
                child: Row(
                  children: [
                    Expanded(
                      child: InkWell(
                        borderRadius: BorderRadius.circular(999),
                        onTap: () => _switchTab(0),
                        child: Center(
                          child: Text(
                            tr('Медиатека'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color:
                                  _tab == 0 ? cs.onPrimary : cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                    ),
                    Expanded(
                      child: InkWell(
                        borderRadius: BorderRadius.circular(999),
                        onTap: () => _switchTab(1),
                        child: Center(
                          child: Text(
                            tr('Глобальный поиск'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w700,
                              color:
                                  _tab == 1 ? cs.onPrimary : cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _searchCtrl,
                onChanged: _onQueryChanged,
                decoration: InputDecoration(
                  hintText: isGlobal
                      ? tr('Найти любой трек (SoundCloud, YouTube)…')
                      : tr('Поиск по любимым и истории…'),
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
                  fillColor: DesktopTokens.s3,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 14),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(999),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Expanded(
                child: isGlobal && _searchingGlobal
                    ? const Center(child: CircularProgressIndicator())
                    : visible.isEmpty
                        ? Center(
                            child: !isGlobal && _loadingHistory
                                ? const CircularProgressIndicator()
                                : Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      if (isGlobal && qTrim.length < 2)
                                        Padding(
                                          padding:
                                              const EdgeInsets.only(bottom: 8),
                                          child: Icon(
                                            Icons.travel_explore_rounded,
                                            size: 32,
                                            color: cs.onSurfaceVariant
                                                .withValues(alpha: 0.7),
                                          ),
                                        ),
                                      Text(
                                        isGlobal
                                            ? (qTrim.length < 2
                                                ? tr('Введите название трека или исполнителя')
                                                : tr('Ничего не найдено'))
                                            : (_pool.isEmpty
                                                ? tr('Лайкните или послушайте треки, чтобы добавить их в витрину')
                                                : tr('Ничего не найдено')),
                                        textAlign: TextAlign.center,
                                        style: TextStyle(
                                          color: cs.onSurfaceVariant,
                                        ),
                                      ),
                                    ],
                                  ),
                          )
                        : ListView.separated(
                            itemCount: visible.length,
                            separatorBuilder: (_, _) =>
                                const SizedBox(height: 4),
                            itemBuilder: (context, i) {
                              final t = visible[i];
                              final k = '${t.source}:${t.id}';
                              final pickIdx = _picked.indexWhere(
                                (x) => '${x.source}:${x.id}' == k,
                              );
                              final picked = pickIdx >= 0;
                              final isFav = _favKeys.contains(k);
                              final dur = _fmtDur(t.durationSec);
                              final subtitle = isGlobal
                                  ? [
                                      t.artist,
                                      t.source == 'youtube'
                                          ? 'YouTube'
                                          : 'SoundCloud',
                                      if (dur.isNotEmpty) dur,
                                    ].join(' · ')
                                  : (isFav
                                      ? t.artist
                                      : '${t.artist} · ${tr('История')}');
                              return Material(
                                color: picked
                                    ? cs.primaryContainer
                                        .withValues(alpha: 0.38)
                                    : Colors.transparent,
                                borderRadius: BorderRadius.circular(14),
                                clipBehavior: Clip.antiAlias,
                                child: InkWell(
                                  onTap: () => _toggleTrack(t),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 7,
                                    ),
                                    decoration: picked
                                        ? BoxDecoration(
                                            borderRadius:
                                                BorderRadius.circular(14),
                                            border: Border.all(
                                              color: cs.primary,
                                              width: 1.2,
                                            ),
                                          )
                                        : null,
                                    child: Row(
                                      children: [
                                        _TrackCoverThumb(
                                          url: t.artwork,
                                          size: 40,
                                          borderRadius: 10,
                                        ),
                                        const SizedBox(width: 12),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                t.title,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: const TextStyle(
                                                  fontSize: 13.5,
                                                  fontWeight: FontWeight.w700,
                                                ),
                                              ),
                                              Text(
                                                subtitle,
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
                                        const SizedBox(width: 8),
                                        Container(
                                          width: 28,
                                          height: 28,
                                          alignment: Alignment.center,
                                          decoration: BoxDecoration(
                                            color: picked
                                                ? cs.primary
                                                : DesktopTokens.s3,
                                            shape: BoxShape.circle,
                                          ),
                                          child: picked
                                              ? Text(
                                                  '${pickIdx + 1}',
                                                  style: TextStyle(
                                                    fontSize: 13,
                                                    fontWeight: FontWeight.w800,
                                                    color: cs.onPrimary,
                                                  ),
                                                )
                                              : null,
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
              ),
              const SizedBox(height: 14),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text(tr('Отмена')),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () => Navigator.of(context).pop(_picked),
                    child: Text(tr('Сохранить')),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    ),
    );
  }
}

// ─────────────────────────────────── Dialog 3: Social Connections (Friends | Followers | Following)

class _SocialConnectionsDialog extends StatefulWidget {
  const _SocialConnectionsDialog({
    required this.bundle,
    required this.initialTab,
    required this.nav,
    required this.onMutated,
  });

  final _ProfileBundle bundle;
  final int initialTab;
  final DesktopNavController nav;
  final VoidCallback onMutated;

  @override
  State<_SocialConnectionsDialog> createState() =>
      _SocialConnectionsDialogState();
}

class _SocialConnectionsDialogState extends State<_SocialConnectionsDialog> {
  final TextEditingController _searchCtrl = TextEditingController();
  late int _tab = widget.initialTab.clamp(0, 2);
  late final List<ProfileUser> _friends = List.of(
    widget.bundle.profile.friends ?? const [],
  );
  late final List<ProfileUser> _followers = List.of(
    widget.bundle.isOwn
        ? widget.bundle.incomingRequests
        : widget.bundle.visitorFollowers,
  );
  late final List<ProfileUser> _followingUsers = List.of(
    widget.bundle.isOwn
        ? widget.bundle.outgoingRequests
        : widget.bundle.visitorFollowing,
  );
  late final List<ProfileArtist> _artists = List.of(
    widget.bundle.profile.followedArtists ?? const [],
  );

  String _query = '';
  Timer? _debounce;
  bool _searchingRemote = false;
  List<ProfileUser> _remoteUsers = const [];
  final Set<int> _busyIds = {};
  final Set<String> _unfollowedArtists = {};

  @override
  void dispose() {
    _debounce?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _onSearchChanged(String raw) {
    final q = raw.trim();
    setState(() => _query = q.toLowerCase());
    _debounce?.cancel();
    if (q.replaceFirst('@', '').length < 2) {
      setState(() {
        _searchingRemote = false;
        _remoteUsers = const [];
      });
      return;
    }
    setState(() => _searchingRemote = true);
    _debounce = Timer(const Duration(milliseconds: 280), () async {
      try {
        final found = await searchPeople(q);
        if (!mounted || _searchCtrl.text.trim().toLowerCase() != _query) return;
        setState(() {
          _searchingRemote = false;
          _remoteUsers = found;
        });
      } catch (_) {
        if (mounted) {
          setState(() {
            _searchingRemote = false;
            _remoteUsers = const [];
          });
        }
      }
    });
  }

  Future<void> _accept(ProfileUser u) async {
    if (_busyIds.contains(u.id)) return;
    setState(() => _busyIds.add(u.id));
    try {
      await Api.instance.addFriend(u.handle);
      if (!mounted) return;
      setState(() {
        _followers.removeWhere((x) => x.id == u.id);
        if (!_friends.any((x) => x.id == u.id)) _friends.insert(0, u);
      });
      widget.onMutated();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(content: Text(tr('Не получилось — проверь интернет'))),
        );
      }
    } finally {
      if (mounted) setState(() => _busyIds.remove(u.id));
    }
  }

  Future<void> _removeOrDecline(
    ProfileUser u, {
    required bool isIncoming,
    required bool isOutgoing,
  }) async {
    if (_busyIds.contains(u.id)) return;
    final ok = await showPolyConfirmDialog(
      context,
      title: isIncoming
          ? tr('Отклонить заявку?')
          : (isOutgoing ? tr('Отменить заявку?') : tr('Удалить из друзей?')),
      message: isIncoming
          ? tr('Заявка в друзья от «{name}» будет отклонена.')
              .replaceAll('{name}', u.name)
          : (isOutgoing
              ? tr('Отправленная заявка в друзья будет отменена.')
              : tr('Пользователь «{name}» будет удалён из списка друзей.')
                  .replaceAll('{name}', u.name)),
    );
    if (!ok || !mounted) return;
    setState(() => _busyIds.add(u.id));
    try {
      await Api.instance.removeFriend(u.handle);
      if (!mounted) return;
      setState(() {
        if (isIncoming) {
          _followers.removeWhere((x) => x.id == u.id);
        } else if (isOutgoing) {
          _followingUsers.removeWhere((x) => x.id == u.id);
        } else {
          _friends.removeWhere((x) => x.id == u.id);
        }
      });
      widget.onMutated();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(content: Text(tr('Не получилось — проверь интернет'))),
        );
      }
    } finally {
      if (mounted) setState(() => _busyIds.remove(u.id));
    }
  }

  Future<void> _toggleArtistFollow(ProfileArtist a) async {
    final key = a.name.toLowerCase();
    final isOff = _unfollowedArtists.contains(key);
    final src = a.source.isEmpty ? 'soundcloud' : a.source;
    setState(() {
      isOff ? _unfollowedArtists.remove(key) : _unfollowedArtists.add(key);
    });
    try {
      if (isOff) {
        await followArtist(source: src, name: a.name, avatar: a.avatar);
      } else {
        await unfollowArtist(source: src, name: a.name);
      }
      widget.onMutated();
    } catch (_) {
      if (mounted) {
        setState(() {
          isOff ? _unfollowedArtists.add(key) : _unfollowedArtists.remove(key);
        });
      }
    }
  }

  void _openUser(ProfileUser u) {
    if (u.handle.isEmpty) return;
    Navigator.of(context).pop();
    final me = Api.instance.account.value;
    if (me != null &&
        ((me.id > 0 && u.id == me.id) ||
            (me.username != null &&
                me.username!.isNotEmpty &&
                me.username!.toLowerCase() == u.handle.toLowerCase()))) {
      widget.nav.selectTab(DesktopNavTab.profile);
    } else {
      widget.nav.openUserProfileView(u.handle);
    }
  }

  void _openArtist(ProfileArtist a) {
    Navigator.of(context).pop();
    widget.nav.openArtistView(
      a.name,
      source: a.source.isEmpty ? null : a.source,
    );
  }

  Widget _userRow(
    ProfileUser u, {
    bool isIncoming = false,
    bool isOutgoing = false,
    bool isFriend = false,
  }) {
    final cs = Theme.of(context).colorScheme;
    final busy = _busyIds.contains(u.id);
    final letter =
        (u.name.isEmpty ? '?' : u.name).characters.first.toUpperCase();

    return ListTile(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      onTap: () => _openUser(u),
      leading: Stack(
        clipBehavior: Clip.none,
        children: [
          _ProfileCircleAvatar(
            url: u.avatarUrl,
            size: 40,
            letter: letter,
          ),
          if (u.online)
            Positioned(
              right: 0,
              bottom: 0,
              child: Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  color: DesktopTokens.ok,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: DesktopTokens.s2,
                    width: 2,
                  ),
                ),
              ),
            ),
        ],
      ),
      title: Row(
        children: [
          Flexible(
            child: Text(
              u.name.isEmpty ? 'Poly Music' : u.name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700),
            ),
          ),
          if (u.tester) ...[
            const SizedBox(width: 6),
            const BetaBadge(compact: true),
          ],
        ],
      ),
      subtitle: u.username != null && u.username!.isNotEmpty
          ? Text(
              '@${u.username}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
            )
          : null,
      trailing: widget.bundle.isOwn && (isIncoming || isOutgoing || isFriend)
          ? (busy
              ? const SizedBox.square(
                  dimension: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (isIncoming)
                      FilledButton.tonal(
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                        ),
                        onPressed: () => _accept(u),
                        child: Text(tr('Принять')),
                      ),
                    IconButton(
                      visualDensity: VisualDensity.compact,
                      tooltip: isIncoming
                          ? tr('Отклонить')
                          : (isOutgoing ? tr('Отменить заявку') : tr('Удалить')),
                      onPressed: () => _removeOrDecline(
                        u,
                        isIncoming: isIncoming,
                        isOutgoing: isOutgoing,
                      ),
                      icon: const Icon(Icons.close_rounded, size: 18),
                    ),
                  ],
                ))
          : const Icon(Icons.chevron_right_rounded, size: 20),
    );
  }

  Widget _artistRow(ProfileArtist a) {
    final cs = Theme.of(context).colorScheme;
    final followed = !_unfollowedArtists.contains(a.name.toLowerCase());
    final letter =
        (a.name.isEmpty ? '?' : a.name).characters.first.toUpperCase();
    return ListTile(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      onTap: () => _openArtist(a),
      leading: _ProfileCircleAvatar(
        url: a.avatar,
        size: 40,
        letter: letter,
        fallbackBg: cs.secondaryContainer,
        fallbackFg: cs.onSecondaryContainer,
      ),
      title: Text(
        a.name,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700),
      ),
      subtitle: Text(
        a.source == 'youtube' ? 'YouTube Music' : 'SoundCloud',
        style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
      ),
      trailing: widget.bundle.isOwn
          ? FilledButton.tonal(
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 12),
              ),
              onPressed: () => _toggleArtistFollow(a),
              child: Text(followed ? tr('В подписках') : tr('Подписаться')),
            )
          : const Icon(Icons.chevron_right_rounded, size: 20),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final followingTotal = _followingUsers.length + _artists.length;
    final title = widget.bundle.isOwn
        ? tr('Друзья и подписки')
        : (widget.bundle.profile.name.isEmpty
            ? tr('Профиль')
            : widget.bundle.profile.name);

    return Theme(
      data: _opaqueProfileDialogTheme(context),
      child: Dialog(
        backgroundColor: DesktopTokens.dialogSurface(context),
        surfaceTintColor: Colors.transparent,
        shape: DesktopTokens.dialogShape(context),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 540, maxHeight: 620),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(22, 20, 22, 18),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 20,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: tr('Закрыть'),
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close_rounded),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _searchCtrl,
                  onChanged: _onSearchChanged,
                  decoration: InputDecoration(
                    hintText: tr('Найти людей или подписки'),
                    prefixIcon: const Icon(Icons.search_rounded, size: 20),
                    suffixIcon: _query.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.close_rounded, size: 18),
                            onPressed: () {
                              _searchCtrl.clear();
                              _onSearchChanged('');
                            },
                          )
                        : null,
                    filled: true,
                    fillColor: DesktopTokens.s3,
                    contentPadding: const EdgeInsets.symmetric(horizontal: 14),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(999),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                if (_query.isEmpty) ...[
                  DesktopSegGlider(
                    selectedIndex: _tab,
                    count: 3,
                    height: 40,
                    backgroundColor: DesktopTokens.s3,
                    pillColor: cs.primary,
                  child: Row(
                    children: [
                      Expanded(
                        child: _SocialSegTab(
                          label: tr('Друзья'),
                          count: _friends.length,
                          active: _tab == 0,
                          onTap: () => setState(() => _tab = 0),
                        ),
                      ),
                      Expanded(
                        child: _SocialSegTab(
                          label: tr('Подписчики'),
                          count: _followers.length,
                          active: _tab == 1,
                          onTap: () => setState(() => _tab = 1),
                        ),
                      ),
                      Expanded(
                        child: _SocialSegTab(
                          label: tr('Подписки'),
                          count: followingTotal,
                          active: _tab == 2,
                          onTap: () => setState(() => _tab = 2),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 10),
              ],
              Expanded(
                child: _query.isNotEmpty
                    ? _buildSearchBody(cs)
                    : _buildTabBody(cs),
              ),
              const SizedBox(height: 10),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(tr('Закрыть')),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
    );
  }

  Widget _buildSearchBody(ColorScheme cs) {
    final matchedArtists = [
      for (final a in _artists)
        if (a.name.toLowerCase().contains(_query)) a,
    ];
    final localUsers = <ProfileUser>[];
    final seenIds = <int>{};
    for (final u in [..._friends, ..._followers, ..._followingUsers]) {
      final matches = u.name.toLowerCase().contains(_query) ||
          (u.username ?? '').toLowerCase().contains(_query);
      if (matches && seenIds.add(u.id)) {
        localUsers.add(u);
      }
    }
    final remoteOnly = [
      for (final u in _remoteUsers)
        if (seenIds.add(u.id)) u,
    ];

    if (_searchingRemote && matchedArtists.isEmpty && localUsers.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (matchedArtists.isEmpty && localUsers.isEmpty && remoteOnly.isEmpty) {
      return Center(
        child: Text(
          tr('Никого не нашли'),
          style: TextStyle(color: cs.onSurfaceVariant),
        ),
      );
    }

    return ListView(
      children: [
        if (matchedArtists.isNotEmpty) ...[
          _subHdr(cs, tr('Исполнители')),
          for (final a in matchedArtists) _artistRow(a),
        ],
        if (localUsers.isNotEmpty || remoteOnly.isNotEmpty) ...[
          _subHdr(cs, tr('Люди')),
          for (final u in localUsers) _userRow(u),
          for (final u in remoteOnly) _userRow(u),
        ],
      ],
    );
  }

  Widget _buildTabBody(ColorScheme cs) {
    switch (_tab) {
      case 0:
        if (_friends.isEmpty) {
          return Center(
            child: Text(
              tr('Пока нет друзей'),
              style: TextStyle(color: cs.onSurfaceVariant),
            ),
          );
        }
        return ListView.builder(
          itemCount: _friends.length,
          itemBuilder: (_, i) => _userRow(_friends[i], isFriend: true),
        );
      case 1:
        if (_followers.isEmpty) {
          return Center(
            child: Text(
              tr('Пока нет подписчиков'),
              style: TextStyle(color: cs.onSurfaceVariant),
            ),
          );
        }
        return ListView.builder(
          itemCount: _followers.length,
          itemBuilder: (_, i) => _userRow(
            _followers[i],
            isIncoming: widget.bundle.isOwn,
          ),
        );
      default:
        if (_followingUsers.isEmpty && _artists.isEmpty) {
          return Center(
            child: Text(
              tr('Пока нет подписок'),
              style: TextStyle(color: cs.onSurfaceVariant),
            ),
          );
        }
        return ListView(
          children: [
            if (_followingUsers.isNotEmpty) ...[
              if (_artists.isNotEmpty) _subHdr(cs, tr('Люди и заявки')),
              for (final u in _followingUsers)
                _userRow(u, isOutgoing: widget.bundle.isOwn),
            ],
            if (_artists.isNotEmpty) ...[
              if (_followingUsers.isNotEmpty) _subHdr(cs, tr('Исполнители')),
              for (final a in _artists) _artistRow(a),
            ],
          ],
        );
    }
  }

  Widget _subHdr(ColorScheme cs, String text) => Padding(
        padding: const EdgeInsets.fromLTRB(10, 10, 10, 4),
        child: Text(
          text.toUpperCase(),
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.8,
            color: cs.onSurfaceVariant,
          ),
        ),
      );
}

class _SocialSegTab extends StatelessWidget {
  const _SocialSegTab({
    required this.label,
    required this.count,
    required this.active,
    required this.onTap,
  });

  final String label;
  final int count;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final fg = active ? cs.onPrimary : cs.onSurfaceVariant;
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Center(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: fg,
                ),
              ),
            ),
            const SizedBox(width: 5),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: active
                    ? cs.onPrimary.withValues(alpha: 0.18)
                    : DesktopTokens.s2,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                '$count',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: fg,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _fmtDur(double sec) {
  final s = sec.round();
  if (s <= 0) return '';
  final m = s ~/ 60;
  final rem = (s % 60).toString().padLeft(2, '0');
  return '$m:$rem';
}

/// Clears cached desktop profile bundles (e.g. on sign-out or session expiry).
void resetDesktopProfileMemoryCache() {
  _DesktopProfileViewState._memOwn = null;
  _DesktopProfileViewState._memOwnId = null;
  _DesktopProfileViewState._memVisitor.clear();
}
