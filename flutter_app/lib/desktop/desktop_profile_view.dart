// Desktop Profile view («Профиль» & `/u/<handle>`) matching `server/src/desktop/views.js` `V.profile` / `V.u`.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import '../poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/rendering.dart';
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
import '../flow_surface.dart'
    show FlowPlasmaTarget, FlowSurfaceCanvas, FlowSurfaceMode, FlowTextVeil;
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
import '../profile_model.dart';
import '../profile_page.dart' show loadPrivacy, profileVersion;
import '../profile_rhythm_widget.dart'
    show ProfileWeeklyRhythm, rollingWeekToMonToSun;
import '../profile_view.dart' show relTime;
import '../search_source_preset.dart'
    show artistSourceDisplayLabel, searchWithSelectedSource;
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
import '../sync.dart'
    show
        cacheLocalAccountMeta,
        flushPendingSyncBeforeLogout,
        loadCachedAccountMeta,
        syncNow,
        toggleArtistFollowWithServer;
import '../theme.dart' show resolveAccentColor, themeAccent;
import '../tile_order.dart' show TileOrder, favTileId;
import '../together.dart' show Together, joinRoom;
import '../ws_client.dart' show WsClient;
import 'desktop_dialogs.dart' show desktopSolidDialogTheme;
import 'desktop_motion.dart' show DesktopCascadeItem;
import 'desktop_qr_login_dialog.dart' show showDesktopQrLoginDialog;
import 'desktop_theme_tokens.dart'
    show DesktopNavController, DesktopNavScope, DesktopNavTab, DesktopTokens;

/// Notifies [DesktopShell] whether the currently displayed profile has a
/// custom photo banner so the background halftone plasma suppresses itself
/// instead of colliding on top of the user's photo (and acts as a clean live
/// fallback backdrop when no banner is set).
final ValueNotifier<bool> desktopProfileHasBanner = ValueNotifier<bool>(false);

const int showcaseMax = 5;
const _bioKey = 'profile_bio_v1';
const _showcaseKey = 'profile_showcase_v1';
const _showcaseMetaKey = 'profile_showcase_meta_v1';
const _bannerKey = 'profile_banner_v1';
const _bannerRemoved = 'removed';
const _cachedOwnProfileKey = 'cached_own_profile_v1';

String? _stripFileUri(String? url) =>
    (url == null || url.isEmpty || url.startsWith('file:')) ? null : url;

String? _safeAccountAvatarUrl(Account? acc) {
  if (acc == null) return null;
  final raw = acc.avatarUrl;
  if (raw != null && raw.isNotEmpty && !raw.startsWith('file:')) return raw;
  final remote = acc.json['avatar'];
  if (remote is String && remote.isNotEmpty) {
    return remote.startsWith('http') ? remote : '$apiBase$remote';
  }
  return null;
}

class _ProfileGlassScope extends InheritedWidget {
  const _ProfileGlassScope({required this.glass, required super.child});

  final bool? glass;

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
  static const int _maxMemVisitors = 24;
  static const int _maxArtistAvatars = 128;

  static _ProfileBundle? _memOwn;
  static int? _memOwnId;
  static final Map<String, _ProfileBundle> _memVisitor = {};
  static final Map<String, String?> _artistAvatars = {};

  static void _putMemVisitor(String key, _ProfileBundle bundle) {
    _memVisitor.remove(key);
    _memVisitor[key] = bundle;
    while (_memVisitor.length > _maxMemVisitors) {
      _memVisitor.remove(_memVisitor.keys.first);
    }
  }

  static void _putArtistAvatar(String name, String? url) {
    _artistAvatars.remove(name);
    _artistAvatars[name] = url;
    while (_artistAvatars.length > _maxArtistAvatars) {
      _artistAvatars.remove(_artistAvatars.keys.first);
    }
  }

  _ProfileBundle? _bundle;
  bool _loading = true;
  String? _error;
  bool _busyFriend = false;
  bool _busyRoom = false;
  bool _syncingAccount = false;
  bool _postingComment = false;
  bool _loadingMoreComments = false;
  String? _friendRoomCode;
  String? _wsProfileTopic;
  int _loadSeq = 0;

  Set<String> _likedKeys = const {};
  String? _playingKey;
  bool _isPlaying = false;
  List<ProfileComment> _extraComments = const [];

  final ScrollController _scrollCtrl = ScrollController();
  final ValueNotifier<bool> _heroWaveVisible = ValueNotifier<bool>(true);
  final TextEditingController _commentCtrl = TextEditingController();
  final FocusNode _commentFocus = FocusNode();
  StreamSubscription<MediaItem?>? _mediaSub;
  StreamSubscription<bool>? _playingSub;

  void _onProfileScroll() {
    if (!_scrollCtrl.hasClients) return;
    final visible = _scrollCtrl.offset < 380.0;
    if (_heroWaveVisible.value != visible) {
      _heroWaveVisible.value = visible;
    }
  }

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

  void _onHistoryChanged() {
    if (!mounted) return;
    if (_bundle?.isOwn == true || _isOwnRoute) {
      unawaited(_refreshOwnStatsOnly());
    }
  }

  Future<void> _refreshOwnStatsOnly() async {
    final cur = _bundle;
    if (cur == null || !cur.isOwn) {
      unawaited(_loadProfile(refresh: false, silent: true));
      return;
    }
    final seq = _loadSeq;
    final epoch = Api.instance.sessionGeneration;
    final stF = _safeCall(() => stats());
    final topF = _safeCall(() => topArtists(limit: 8));
    final histF = _safeCall(() => listenHistory());
    final weekF = _safeCall(() => weekSummary());
    final bucketsF = _safeCall(() => listenBuckets());

    final st = await stF;
    final top = await topF ?? const <(String, int)>[];
    final hist = await histF ?? const <(Track, DateTime)>[];
    final wk = await weekF;
    final (bucketWeek, bucketParts) = await bucketsF ?? (null, null);
    if (!mounted || seq != _loadSeq || epoch != Api.instance.sessionGeneration) {
      return;
    }

    final latest = _bundle;
    if (latest == null || !latest.isOwn) return;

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

    final prevStats = latest.profile.stats;
    final wkMonToSun = wk != null
        ? rollingWeekToMonToSun(wk.days, from: wk.from)
        : (bucketWeek != null && bucketWeek.length == 7
            ? rollingWeekToMonToSun(bucketWeek)
            : null);
    final nextStats = ProfileStats(
      hours: st?.hours ?? prevStats?.hours ?? 0,
      plays: st?.plays ?? prevStats?.plays ?? 0,
      topArtists: top.isNotEmpty ? top : (prevStats?.topArtists ?? const []),
      tracksInLibrary: prevStats?.tracksInLibrary ?? 0,
      weekHours: wkMonToSun ?? prevStats?.weekHours,
      dayParts: dayParts ?? prevStats?.dayParts,
    );
    final nextProfile = latest.profile.copyWith(stats: nextStats);
    final nextBundle = latest.copyWith(
      profile: nextProfile,
      weekData: wk ?? latest.weekData,
      dayParts: dayParts ?? latest.dayParts,
    );
    _memOwn = nextBundle;
    setState(() => _bundle = nextBundle);
    _prefetchArtistAvatars(nextStats.topArtists);
  }

  void _onProfileVersionChanged() {
    if (!mounted) return;
    unawaited(_loadProfile(refresh: true, silent: true));
  }

  @override
  void initState() {
    super.initState();
    _scrollCtrl.addListener(_onProfileScroll);
    _syncAudioState();
    _hookAudio();
    Api.instance.account.addListener(_onLocalDataChanged);
    profileVersion.addListener(_onProfileVersionChanged);
    favoritesVersion.addListener(_onLocalDataChanged);
    playlistsVersion.addListener(_onLocalDataChanged);
    historyVersion.addListener(_onHistoryChanged);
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
      _loadingMoreComments = false;
      _heroWaveVisible.value =
          !_scrollCtrl.hasClients || _scrollCtrl.offset < 380.0;
      _syncWsTopic(0);
      _primeFromMemory();
      unawaited(_loadProfile(refresh: true));
    }
  }

  @override
  void dispose() {
    _scrollCtrl.removeListener(_onProfileScroll);
    _scrollCtrl.dispose();
    _heroWaveVisible.dispose();
    Api.instance.account.removeListener(_onLocalDataChanged);
    profileVersion.removeListener(_onProfileVersionChanged);
    favoritesVersion.removeListener(_onLocalDataChanged);
    playlistsVersion.removeListener(_onLocalDataChanged);
    historyVersion.removeListener(_onHistoryChanged);
    WsClient.instance.commentsVersion.removeListener(_onWsCommentsChanged);
    _mediaSub?.cancel();
    _playingSub?.cancel();
    _commentCtrl.dispose();
    _commentFocus.dispose();
    _syncWsTopic(0);
    if (desktopProfileHasBanner.value) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        desktopProfileHasBanner.value = false;
      });
    }
    super.dispose();
  }

  void _syncProfileBannerFlag(Profile? profile) {
    final hasBanner =
        profile?.bannerUrl != null && profile!.bannerUrl!.trim().isNotEmpty;
    if (desktopProfileHasBanner.value == hasBanner) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) desktopProfileHasBanner.value = hasBanner;
    });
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
      final k = _cleanHandle.toLowerCase();
      final cached = _memVisitor.remove(k);
      if (cached != null) _memVisitor[k] = cached;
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
      avatarUrl: _safeAccountAvatarUrl(acc),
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
    final epoch = Api.instance.sessionGeneration;
    var acc = Api.instance.account.value;
    if ((acc == null ||
            (acc.id <= 0 && (acc.username == null || acc.username!.isEmpty))) &&
        Api.instance.signedIn) {
      final cachedAcc = await _safeCall(() => loadCachedAccountMeta());
      if (epoch != Api.instance.sessionGeneration) return;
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

    if (!mounted || seq != _loadSeq || epoch != Api.instance.sessionGeneration) {
      return;
    }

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
    if (!mounted || seq != _loadSeq || epoch != Api.instance.sessionGeneration) {
      return;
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
        await File(banner).exists();
    if (!mounted || seq != _loadSeq || epoch != Api.instance.sessionGeneration) {
      return;
    }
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

    final weekHours = (wk != null
            ? rollingWeekToMonToSun(wk.days, from: wk.from)
            : null) ??
        (bucketWeek != null && bucketWeek.length == 7
            ? rollingWeekToMonToSun(bucketWeek)
            : null) ??
        cachedOwnP?.stats?.weekHours;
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
      avatarUrl: _safeAccountAvatarUrl(acc) ??
          _stripFileUri(srvP?.avatarUrl) ??
          _stripFileUri(cachedOwnP?.avatarUrl),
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

    if (!mounted || seq != _loadSeq || epoch != Api.instance.sessionGeneration) {
      return;
    }

    if (!networkFailed || cachedOwnP == null) {
      final cacheJson = profile.toJson();
      final safeAv = _stripFileUri(profile.avatarUrl);
      if (safeAv != null) {
        cacheJson['avatar_url'] = safeAv;
      } else {
        cacheJson.remove('avatar_url');
      }
      final safeBan =
          _stripFileUri(profile.bannerUrl) ?? _stripFileUri(serverBanner);
      if (safeBan != null) {
        cacheJson['banner_url'] = safeBan;
      } else {
        cacheJson.remove('banner_url');
      }
      unawaited(
        _safeCall(
          () => setSetting(
            key: _cachedOwnProfileKey,
            value: jsonEncode(cacheJson),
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

    setState(() {
      _bundle = nextBundle;
      _loading = false;
      _error = null;
      _extraComments = const [];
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
    final epoch = Api.instance.sessionGeneration;
    if (!silent && _bundle == null && mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }

    // Show disk cache immediately while live request runs.
    if (!silent && _bundle == null) {
      final cachedJson = await _safeCall(() => Api.instance.cachedUser(handle));
      if (cachedJson != null &&
          mounted &&
          seq == _loadSeq &&
          epoch == Api.instance.sessionGeneration) {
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
      if (!mounted ||
          seq != _loadSeq ||
          epoch != Api.instance.sessionGeneration) {
        return;
      }
      setState(() {
        _loading = false;
        _error = tr('Войди в аккаунт, чтобы просматривать профили');
      });
      return;
    }

    try {
      final raw = await Api.instance.user(handle, refresh: refresh);
      if (!mounted ||
          seq != _loadSeq ||
          epoch != Api.instance.sessionGeneration) {
        return;
      }
      final parsed = _parseVisitorBundle(raw);
      if (parsed.profile.id > 0 &&
          parsed.profile.id == Api.instance.account.value?.id) {
        await _loadOwn(seq, refresh: refresh);
        return;
      }
      _putMemVisitor(handle.toLowerCase(), parsed);
      if (parsed.profile.handle.isNotEmpty) {
        _putMemVisitor(parsed.profile.handle.toLowerCase(), parsed);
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
        seq: seq,
        epoch: epoch,
      );
    } catch (e) {
      if (!mounted ||
          seq != _loadSeq ||
          epoch != Api.instance.sessionGeneration) {
        return;
      }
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

  void _refreshFriendRoom(
    String handle, {
    required int seq,
    required int epoch,
  }) {
    if (handle.isEmpty || _inTest) return;
    final reqHandle = handle.toLowerCase();
    Api.instance.roomOf(handle).then((r) {
      if (!mounted || seq != _loadSeq || epoch != Api.instance.sessionGeneration) {
        return;
      }
      final cur = _bundle?.profile;
      final curHandle = (cur != null && cur.handle.isNotEmpty
              ? cur.handle
              : _cleanHandle)
          .toLowerCase();
      if (curHandle != reqHandle) return;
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
          _putArtistAvatar(name, url);
          if (mounted && url != null && url.isNotEmpty) {
            setState(() {});
          }
        }).catchError((_) {
          if (!_artistAvatars.containsKey(name)) {
            _putArtistAvatar(name, null);
          }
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
    final clampedStart = startIndex.clamp(0, list.length - 1);
    final target = list[clampedStart];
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
    int? resolvedStartIdx;
    for (var i = 0; i < list.length; i++) {
      final t = await _resolveTrack(list[i]);
      if (t != null) {
        if (i == clampedStart) resolvedStartIdx = resolved.length;
        resolved.add(t);
      }
    }
    if (resolved.isEmpty) return;
    final matchedIdx = resolvedStartIdx ??
        resolved.indexWhere((t) => '${t.source}:${t.id}' == targetKey);
    final idx =
        matchedIdx >= 0 ? matchedIdx : clampedStart.clamp(0, resolved.length - 1);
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
    if (!mounted || t == null) return;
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
    final seq = _loadSeq;
    final epoch = Api.instance.sessionGeneration;
    final targetId = p.id;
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
      if (!ok ||
          !mounted ||
          seq != _loadSeq ||
          epoch != Api.instance.sessionGeneration) {
        return;
      }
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
      if (_bundle?.profile.id == targetId) {
        _bundle = _bundle?.copyWith(
          profile: p.copyWith(friendState: nextState),
        );
      }
    });

    try {
      if (!decline &&
          (prevState == FriendState.none || prevState == FriendState.incoming)) {
        final r = await Api.instance.addFriend(targetHandle);
        if (epoch != Api.instance.sessionGeneration) return;
        if (r['state'] == 'friends') {
          _snack(tr('Добавлен в друзья'));
        } else {
          _snack(tr('Заявка отправлена'));
        }
      } else {
        await Api.instance.removeFriend(targetHandle);
        if (epoch != Api.instance.sessionGeneration) return;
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
      if (mounted && seq == _loadSeq) {
        await _loadProfile(refresh: true, silent: true);
      }
    } catch (e) {
      if (mounted &&
          seq == _loadSeq &&
          epoch == Api.instance.sessionGeneration &&
          _bundle?.profile.id == targetId) {
        setState(() {
          _bundle = _bundle?.copyWith(
            profile: p.copyWith(friendState: prevState),
          );
        });
      }
      if (mounted && epoch == Api.instance.sessionGeneration) {
        final msg = e is ApiException && e.code != 'network'
            ? e.message
            : tr('Не получилось — проверь интернет');
        _snack(msg);
      }
    } finally {
      if (mounted) setState(() => _busyFriend = false);
    }
  }

  Future<void> _listenTogetherWith(Profile p) async {
    if (_busyRoom) return;
    final seq = _loadSeq;
    final epoch = Api.instance.sessionGeneration;
    final targetHandle = p.handle.isNotEmpty ? p.handle : _cleanHandle;
    if (targetHandle.isEmpty) return;

    setState(() => _busyRoom = true);
    try {
      final latestCode = await Api.instance
          .roomOf(targetHandle)
          .then((r) => r['code'] as String?, onError: (_) => _friendRoomCode);
      if (!mounted ||
          seq != _loadSeq ||
          epoch != Api.instance.sessionGeneration) {
        return;
      }
      if (latestCode != _friendRoomCode) {
        setState(() => _friendRoomCode = latestCode);
      }
      if (latestCode != null && latestCode.isNotEmpty) {
        if (Together.instance.code != latestCode) {
          await joinRoom(context, latestCode);
        }
        if (mounted &&
            epoch == Api.instance.sessionGeneration &&
            Together.instance.active) {
          widget.nav.selectTab(DesktopNavTab.together);
        }
        return;
      }
      if (!Together.instance.active) {
        await Together.instance.create();
      }
      await Together.instance.invite(targetHandle);
      if (!mounted || epoch != Api.instance.sessionGeneration) return;
      _snack(tr('Приглашение отправлено'));
      widget.nav.selectTab(DesktopNavTab.together);
    } on ApiException catch (e) {
      if (mounted && epoch == Api.instance.sessionGeneration) {
        _snack(
          e.code == 'network' ? tr('Не получилось — проверь интернет') : e.message,
        );
      }
    } catch (_) {
      if (mounted && epoch == Api.instance.sessionGeneration) {
        _snack(tr('Не получилось — проверь интернет'));
      }
    } finally {
      if (mounted) setState(() => _busyRoom = false);
    }
  }

  Future<void> _submitComment(Profile p) async {
    final text = _commentCtrl.text.trim();
    if (text.isEmpty || _postingComment) return;
    final seq = _loadSeq;
    final epoch = Api.instance.sessionGeneration;
    final targetHandle = p.handle.isNotEmpty ? p.handle : _cleanHandle;
    if (targetHandle.isEmpty) {
      _snack(tr('Войди в аккаунт, чтобы оставлять комментарии'));
      return;
    }
    setState(() => _postingComment = true);
    _commentCtrl.clear();
    try {
      await postProfileComment(context, targetHandle, text);
      if (mounted &&
          seq == _loadSeq &&
          epoch == Api.instance.sessionGeneration) {
        await _loadProfile(refresh: true, silent: true);
      }
    } catch (_) {
      if (mounted && epoch == Api.instance.sessionGeneration) {
        _snack(tr('Не получилось — проверь интернет'));
      }
    } finally {
      if (mounted) setState(() => _postingComment = false);
    }
  }

  Future<void> _loadMoreComments(Profile p) async {
    if (_loadingMoreComments) return;
    final seq = _loadSeq;
    final epoch = Api.instance.sessionGeneration;
    final targetHandle = p.handle.isNotEmpty ? p.handle : _cleanHandle;
    if (targetHandle.isEmpty) return;
    final reqHandle = targetHandle.toLowerCase();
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
      final parsed = <ProfileComment>[];
      for (final c in rawList) {
        if (c is! Map) continue;
        final m = Map<String, dynamic>.from(c);
        final rawAuthor = m['author'];
        final safeAuthor = rawAuthor is Map
            ? parseProfileUser(Map<String, dynamic>.from(rawAuthor))
            : const ProfileUser(id: 0, name: '');
        parsed.add(
          ProfileComment(
            id: m['id'] is num ? (m['id'] as num).toInt() : 0,
            author: safeAuthor,
            text: m['text'] is String ? m['text'] as String : '',
            at: DateTime.fromMillisecondsSinceEpoch(
              m['at'] is num ? (m['at'] as num).toInt() : 0,
            ),
            canDelete: m['can_delete'] == true,
            likes: m['likes'] is num ? (m['likes'] as num).toInt() : 0,
            liked: m['liked'] == true,
          ),
        );
      }
      if (!mounted ||
          seq != _loadSeq ||
          epoch != Api.instance.sessionGeneration) {
        return;
      }
      final cur = _bundle?.profile;
      final curHandle = (cur != null && cur.handle.isNotEmpty
              ? cur.handle
              : _cleanHandle)
          .toLowerCase();
      if (curHandle != reqHandle) return;
      final existingIds = <int>{
        for (final x in cur?.comments ?? const <ProfileComment>[]) x.id,
        for (final x in _extraComments) x.id,
      };
      setState(() {
        _extraComments = [
          ..._extraComments,
          for (final c in parsed)
            if (c.id > 0 && existingIds.add(c.id)) c,
        ];
      });
    } catch (_) {
      if (mounted &&
          seq == _loadSeq &&
          epoch == Api.instance.sessionGeneration) {
        _snack(tr('Не получилось — проверь интернет'));
      }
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

  void _openAccountView() {
    tick();
    (DesktopNavScope.peek(context) ?? widget.nav)
        .selectTab(DesktopNavTab.account);
  }

  Future<void> _syncOwnAccount() async {
    if (_syncingAccount || _inTest) return;
    setState(() => _syncingAccount = true);
    try {
      await syncNow();
      if (!mounted) return;
      await _loadProfile(refresh: true, silent: true);
      if (mounted) _snack(tr('Синхронизация завершена'));
    } catch (e) {
      if (mounted) _snack('${tr('Ошибка синхронизации')}: $e');
    } finally {
      if (mounted) setState(() => _syncingAccount = false);
    }
  }

  Future<void> _confirmLogout() async {
    final ok = await showPolyConfirmDialog(
      context,
      title: tr('Выйти из аккаунта?'),
      message: tr(
        'Локальные данные этого аккаунта на устройстве будут очищены — при следующем входе они снова загрузятся из облака.',
      ),
      yesLabel: tr('Выйти'),
      isDanger: true,
    );
    if (!ok || !mounted) return;
    try {
      if (Together.instance.active) {
        await Together.instance.leave();
      }
      await flushPendingSyncBeforeLogout();
      await Api.instance.logout();
      _memOwn = null;
      _memOwnId = null;
      if (mounted) {
        unawaited(_loadProfile(refresh: true, silent: true));
      }
    } catch (e) {
      if (mounted) _snack('${tr('Ошибка')}: $e');
    }
  }

  Widget _buildOwnProfileMoreButton(
    BuildContext context,
    _ProfileBundle b, {
    required Color canvasBg,
  }) {
    final p = b.profile;
    return ValueListenableBuilder<Account?>(
      valueListenable: Api.instance.account,
      builder: (context, acc, _) {
        final hasAccount = Api.instance.signedIn || acc != null;
        final entries = <_ProfileMoreEntry>[
          _ProfileMoreEntry(
            icon: Icons.edit_outlined,
            label: tr('Изменить профиль'),
            onTap: () => unawaited(_openEditProfileDialog(b)),
          ),
          _ProfileMoreEntry(
            icon: Icons.share_outlined,
            label: tr('Поделиться'),
            onTap: () => unawaited(_shareProfile(p)),
          ),
          const _ProfileMoreEntry.divider(),
          _ProfileMoreEntry(
            icon: Icons.manage_accounts_outlined,
            label: hasAccount
                ? tr('Аккаунт и устройства')
                : tr('Войти в аккаунт'),
            onTap: _openAccountView,
          ),
          if (hasAccount)
            _ProfileMoreEntry(
              icon: Icons.sync_rounded,
              label: _syncingAccount
                  ? tr('Синхронизация…')
                  : tr('Синхронизировать'),
              enabled: !_syncingAccount,
              onTap: () => unawaited(_syncOwnAccount()),
            ),
          _ProfileMoreEntry(
            icon: Icons.qr_code_2_rounded,
            label: tr('Войти по QR'),
            onTap: () => unawaited(showDesktopQrLoginDialog(context)),
          ),
          if (hasAccount) ...[
            const _ProfileMoreEntry.divider(),
            _ProfileMoreEntry(
              icon: Icons.logout_rounded,
              label: tr('Выйти'),
              danger: true,
              onTap: () => unawaited(_confirmLogout()),
            ),
          ],
        ];
        return _ProfileMorePopoverButton(
          canvasBg: canvasBg,
          entries: entries,
        );
      },
    );
  }

  Future<void> _openShowcasePickerDialog(_ProfileBundle b) async {
    final seq = _loadSeq;
    final epoch = Api.instance.sessionGeneration;
    final picked = await showDialog<List<Track>>(
      context: context,
      builder: (ctx) => _ShowcasePickerDialog(
        initialPicked: b.showcaseTracks,
        initialFavorites: b.favorites,
      ),
    );
    if (picked == null ||
        !mounted ||
        seq != _loadSeq ||
        epoch != Api.instance.sessionGeneration) {
      return;
    }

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
    if (!mounted ||
        seq != _loadSeq ||
        epoch != Api.instance.sessionGeneration) {
      return;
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

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;

    if (_loading && _bundle == null) {
      return Stack(
        children: [
          if (!_isOwnRoute)
            Positioned(top: 10, left: 22, child: _buildBackPill(context)),
          const Center(child: PolyLiquidLoader()),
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
    _syncProfileBannerFlag(b.profile);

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
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final canvasBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final p = b.profile;
    final banUrl = p.bannerUrl;
    final hasBanner = banUrl != null && banUrl.trim().isNotEmpty;

    return SingleChildScrollView(
      controller: _scrollCtrl,
      padding: const EdgeInsets.only(bottom: 40),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Full-bleed V7 fashion-minimalism Hero (clean banner OR transparent plasma fallback)
          DesktopCascadeItem(
            index: 0,
            child: _buildHeroCard(
              context,
              b,
              canvasBg: canvasBg,
              hasBanner: hasBanner,
            ),
          ),
          if (b.offline) ...[
            const SizedBox(height: 12),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 34),
              child: _buildOfflineRow(context),
            ),
          ],
          Padding(
            padding: const EdgeInsets.fromLTRB(34, 0, 34, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DesktopCascadeItem(
                  index: 1,
                  child: _buildMetaStrip(context, b),
                ),
                DesktopCascadeItem(
                  index: 2,
                  child: _buildEditorialSpread(context, b),
                ),
                if (p.joinedAt != null) ...[
                  const SizedBox(height: 28),
                  _buildJoinedFooter(context, p.joinedAt!),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBackPill(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final bg = isDark
        ? const Color(0xFF000000).withValues(alpha: 0.56)
        : const Color(0xFFF4F3EE).withValues(alpha: 0.78);
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () {
          tick();
          widget.nav.goBack();
        },
        child: Container(
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(999),
            border: Border.all(color: ink.withValues(alpha: 0.18), width: 1),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.arrow_back_rounded, size: 15, color: ink),
              const SizedBox(width: 6),
              Text(
                tr('Назад'),
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: ink,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildOfflineRow(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: ink.withValues(alpha: 0.085)),
          bottom: BorderSide(color: ink.withValues(alpha: 0.085)),
        ),
      ),
      child: Row(
        children: [
          Icon(Icons.cloud_off_rounded, size: 16, color: ink.withValues(alpha: 0.54)),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              tr('Нет связи с сервером — показан локальный профиль'),
              style: TextStyle(fontSize: 12.5, color: ink.withValues(alpha: 0.54)),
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

  // ─────────────────────────────────── 1. Full-Bleed Fashion-Minimalism Hero
  Widget _buildHeroCard(
    BuildContext context,
    _ProfileBundle b, {
    required Color canvasBg,
    required bool hasBanner,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.11);
    final p = b.profile;
    final banUrl = p.bannerUrl;

    return LayoutBuilder(
      builder: (context, c) {
        final compact = c.maxWidth < 740;
        final banH = hasBanner ? (compact ? 170.0 : 210.0) : 0.0;
        final avatarSize = compact ? 84.0 : 108.0;
        final padH = compact ? 22.0 : 34.0;
        final topMinH = hasBanner ? (compact ? 56.0 : 84.0) : 36.0;

        final avatar = _buildHeroAvatar(
          context,
          p,
          size: avatarSize,
          ringColor: canvasBg,
        );
        final identity = _buildHeroIdentity(
          context,
          b,
          compact: compact,
          hasBanner: hasBanner,
        );
        final actions = _buildHeroActions(context, b);

        return Stack(
          clipBehavior: Clip.none,
          children: [
            if (hasBanner && banUrl != null)
              Positioned(
                top: 0,
                left: 0,
                right: 0,
                height: banH,
                child: _buildBannerStrip(context, banUrl, canvasBg: canvasBg),
              ),
            Padding(
              padding: EdgeInsets.fromLTRB(padH, 10, padH, 0),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Padding(
                    padding: EdgeInsets.only(bottom: hasBanner ? 0 : 8),
                    child: ConstrainedBox(
                      constraints: BoxConstraints(minHeight: topMinH),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (!_isOwnRoute) _buildBackPill(context),
                          const Spacer(),
                          if (b.isOwn)
                            _buildOwnProfileMoreButton(
                              context,
                              b,
                              canvasBg: canvasBg,
                            ),
                        ],
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.only(bottom: 20),
                    decoration: BoxDecoration(
                      border: Border(bottom: BorderSide(color: hairline, width: 1)),
                    ),
                    child: compact
                        ? Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Row(
                                crossAxisAlignment: CrossAxisAlignment.end,
                                children: [
                                  avatar,
                                  const SizedBox(width: 18),
                                  Expanded(child: identity),
                                ],
                              ),
                              if (actions != null) ...[
                                const SizedBox(height: 14),
                                actions,
                              ],
                            ],
                          )
                        : Row(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              avatar,
                              const SizedBox(width: 24),
                              Expanded(child: identity),
                              if (actions != null) ...[
                                const SizedBox(width: 16),
                                Padding(
                                  padding: const EdgeInsets.only(bottom: 4),
                                  child: actions,
                                ),
                              ],
                            ],
                          ),
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildBannerStrip(
    BuildContext context,
    String bannerUrl, {
    required Color canvasBg,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return RepaintBoundary(
      child: ClipRect(
        child: ShaderMask(
          blendMode: BlendMode.dstIn,
          shaderCallback: (bounds) => LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              Colors.white.withValues(alpha: isDark ? 0.76 : 0.86),
              Colors.white.withValues(alpha: isDark ? 0.86 : 0.92),
              Colors.white.withValues(alpha: 0.14),
              Colors.transparent,
              Colors.transparent,
            ],
            stops: const [0.0, 0.34, 0.76, 0.91, 1.0],
          ).createShader(bounds),
          child: Image(
            image: artProvider(bannerUrl, size: 1200),
            fit: BoxFit.cover,
            alignment: const Alignment(0, -0.15),
            filterQuality: FilterQuality.medium,
            gaplessPlayback: true,
            errorBuilder: (_, _, _) => const SizedBox.shrink(),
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final hasArt = p.avatarUrl != null && p.avatarUrl!.isNotEmpty;
    final fallbackBg = isDark ? const Color(0xFF121215) : const Color(0xFFE4E2DC);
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
            fontSize: size * 0.36,
            fontWeight: FontWeight.w700,
            color: ink,
          ),
        ),
      ),
    );

    // Pure monochrome flush circular avatar: crisp 1px rim directly hugging photo (zero double halo).
    return SizedBox.square(
      dimension: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: fallbackBg,
            ),
            foregroundDecoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: ink.withValues(alpha: isDark ? 0.16 : 0.12),
                width: 1.0,
              ),
            ),
            clipBehavior: Clip.antiAlias,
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
          if (isLive)
            Positioned(
              right: 3,
              bottom: 3,
              child: Container(
                width: 13,
                height: 13,
                decoration: BoxDecoration(
                  color: const Color(0xFF7FDCA4),
                  shape: BoxShape.circle,
                  border: Border.all(color: ringColor, width: 2.2),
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
    bool hasBanner = false,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final p = b.profile;
    final handle = p.handle;
    final act = p.activity;

    final statusParts = <String>[];
    if (handle.isNotEmpty) statusParts.add('@${handle.toUpperCase()}');
    if (p.currentTrack != null || act?.kind == ActivityKind.listening || act?.kind == ActivityKind.online) {
      statusParts.add(tr('В СЕТИ').toUpperCase());
    } else if (act?.lastSeen != null) {
      statusParts.add('${tr('БЫЛ(А)')} ${relTime(act!.lastSeen!)}'.toUpperCase());
    }

    return FlowTextVeil(
      enabled: !hasBanner,
      padX: 26,
      padY: 14,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (statusParts.isNotEmpty)
            Text(
              statusParts.join(' · '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                letterSpacing: 1.35,
                color: ink2,
              ),
            ),
          const SizedBox(height: 4),
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  p.name.isEmpty ? 'Poly Music' : p.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: compact ? 26 : 34,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -1.1,
                    height: 1.06,
                    color: ink,
                  ),
                ),
              ),
              if (p.tester) ...[
                const SizedBox(width: 10),
                const BetaBadge(size: 30),
              ],
            ],
          ),
          if (p.bio != null && p.bio!.trim().isNotEmpty) ...[
            const SizedBox(height: 6),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: Text(
                p.bio!.trim(),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13.2,
                  height: 1.4,
                  color: ink2,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildMetaStrip(BuildContext context, _ProfileBundle b) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.11);
    final p = b.profile;
    final act = p.activity;
    final liveTrack = p.currentTrack ??
        (act?.kind == ActivityKind.listening ? act?.track : null);
    final counters = _buildHeroCounters(context, b);

    if (counters.isEmpty && liveTrack == null) {
      return const SizedBox.shrink();
    }

    return Container(
      padding: const EdgeInsets.symmetric(vertical: 14),
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: hairline, width: 1)),
      ),
      child: Row(
        children: [
          Expanded(
            child: Wrap(
              spacing: 26,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: counters,
            ),
          ),
          if (liveTrack != null) ...[
            const SizedBox(width: 16),
            MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                onTap: () => _playSingleProfileTrack(liveTrack),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.graphic_eq_rounded, size: 15, color: ink),
                    const SizedBox(width: 8),
                    _TrackCoverThumb(
                      url: liveTrack.artwork,
                      size: 22,
                      borderRadius: 4,
                    ),
                    const SizedBox(width: 8),
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 240),
                      child: Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(
                              text: liveTrack.title,
                              style: TextStyle(
                                fontSize: 12.2,
                                fontWeight: FontWeight.w600,
                                color: ink,
                              ),
                            ),
                            if (liveTrack.artist.isNotEmpty)
                              TextSpan(
                                text: ' · ${liveTrack.artist}',
                                style: TextStyle(
                                  fontSize: 12.2,
                                  color: ink2,
                                ),
                              ),
                          ],
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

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

  Widget _monoPillButton({
    required BuildContext context,
    required String label,
    required VoidCallback? onTap,
    bool primary = true,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final bg = primary
        ? ink
        : Colors.transparent;
    final fg = primary
        ? (isDark ? const Color(0xFF050506) : const Color(0xFFF4F3EE))
        : ink;
    final resolvedBg = primary
        ? bg
        : (isDark
            ? const Color(0xFF08080A)
            : const Color(0xFF111214).withValues(alpha: 0.06));
    return Material(
      color: resolvedBg,
      borderRadius: BorderRadius.circular(10),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          height: 34,
          padding: const EdgeInsets.symmetric(horizontal: 15),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(10),
            border: primary
                ? null
                : Border.all(
                    color: isDark
                        ? Colors.white.withValues(alpha: 0.12)
                        : Colors.transparent,
                    width: 1,
                  ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                label,
                style: TextStyle(
                  fontSize: 12.4,
                  fontWeight: FontWeight.w600,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _monoCircleIcon({
    required BuildContext context,
    required IconData icon,
    required String tooltip,
    required VoidCallback? onTap,
    bool badge = false,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final bg = isDark
        ? const Color(0xFF08080A)
        : const Color(0xFF111214).withValues(alpha: 0.06);
    return Tooltip(
      message: tooltip,
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(10),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: BorderRadius.circular(10),
          onTap: onTap,
          child: Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: isDark
                    ? Colors.white.withValues(alpha: 0.12)
                    : Colors.transparent,
                width: 1,
              ),
            ),
            alignment: Alignment.center,
            child: Badge(
              isLabelVisible: badge,
              smallSize: 7,
              backgroundColor: const Color(0xFF7FDCA4),
              child: Icon(icon, size: 16, color: ink),
            ),
          ),
        ),
      ),
    );
  }

  Widget? _buildHeroActions(BuildContext context, _ProfileBundle b) {
    final p = b.profile;

    if (b.isOwn) {
      return null;
    }

    final targetHandle = p.handle.isNotEmpty ? p.handle : _cleanHandle;
    if (targetHandle.isEmpty) return null;

    final friendWidgets = <Widget>[];
    switch (p.friendState) {
      case FriendState.none:
        friendWidgets.add(
          _monoPillButton(
            context: context,
            label: tr('В друзья'),
            onTap: _busyFriend ? null : () => _handleFriendAction(p),
            primary: true,
          ),
        );
      case FriendState.outgoing:
        friendWidgets.add(
          _monoPillButton(
            context: context,
            label: tr('Заявка отправлена'),
            onTap: _busyFriend ? null : () => _handleFriendAction(p),
            primary: false,
          ),
        );
      case FriendState.incoming:
        friendWidgets.add(
          _monoPillButton(
            context: context,
            label: tr('Принять'),
            onTap: _busyFriend ? null : () => _handleFriendAction(p),
            primary: true,
          ),
        );
        friendWidgets.add(
          _monoCircleIcon(
            context: context,
            icon: Icons.close_rounded,
            tooltip: tr('Отклонить заявку'),
            onTap: _busyFriend ? null : () => _handleFriendAction(p, decline: true),
          ),
        );
      case FriendState.friends:
        friendWidgets.add(
          _monoPillButton(
            context: context,
            label: tr('В друзьях'),
            onTap: _busyFriend ? null : () => _handleFriendAction(p),
            primary: false,
          ),
        );
    }

    return Wrap(
      spacing: 8,
      runSpacing: 8,
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        ...friendWidgets,
        _monoCircleIcon(
          context: context,
          icon: Icons.groups_outlined,
          tooltip: _friendRoomCode != null && _friendRoomCode!.isNotEmpty
              ? tr('Присоединиться к комнате')
              : tr('Слушать вместе'),
          onTap: _busyRoom ? null : () => _listenTogetherWith(p),
          badge: _friendRoomCode != null && _friendRoomCode!.isNotEmpty,
        ),
        _monoCircleIcon(
          context: context,
          icon: Icons.share_outlined,
          tooltip: tr('Поделиться профилем'),
          onTap: () => _shareProfile(p),
        ),
      ],
    );
  }

  // ─────────────────────────────────── 2. Editorial 2-Column Spread (Zero boxes, dynamic flow!)
  bool _hasCommentsSection(_ProfileBundle b) {
    final p = b.profile;
    return p.comments != null || p.commentsClosed || b.isOwn;
  }

  Widget _buildEditorialSpread(BuildContext context, _ProfileBundle b) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.11);
    final p = b.profile;
    final showcaseList = p.showcase;
    final hasShowcase =
        b.isOwn || (showcaseList != null && showcaseList.isNotEmpty);
    final hasPlaylists = _hasPlaylistsSection(b);
    final hasRhythm = _hasStatsSection(b);
    final hasComments = _hasCommentsSection(b);

    final leftItems = <Widget>[
      if (hasShowcase) _buildShowcaseSection(context, b),
      if (hasShowcase && hasPlaylists)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 20),
          child: Divider(height: 1, thickness: 1, color: hairline),
        ),
      if (hasPlaylists) _buildPlaylistsSection(context, b),
    ];

    final rightItems = <Widget>[
      if (hasRhythm) _buildWeeklyRhythmSection(context, b),
      if (hasRhythm && hasComments)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 18),
          child: Divider(height: 1, thickness: 1, color: hairline),
        ),
      if (hasComments) _buildCommentsSection(context, b),
    ];

    if (leftItems.isEmpty && rightItems.isEmpty) {
      return const SizedBox.shrink();
    }

    return LayoutBuilder(
      builder: (context, c) {
        final wide = c.maxWidth >= 820 && leftItems.isNotEmpty && rightItems.isNotEmpty;
        if (!wide) {
          return Padding(
            padding: const EdgeInsets.only(top: 20),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                ...leftItems,
                if (leftItems.isNotEmpty && rightItems.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 20),
                    child: Divider(height: 1, thickness: 1, color: hairline),
                  ),
                ...rightItems,
              ],
            ),
          );
        }

        // No IntrinsicHeight! LayoutBuilder inside IntrinsicHeight under-reports height
        // and clips playlists under the footer. CustomPaint draws the 1px vertical
        // hairline cleanly across whichever column is taller while scrolling 100% smoothly.
        final leftFrac = c.maxWidth >= 1560
            ? 0.60
            : (c.maxWidth >= 1240 ? 0.57 : 0.54);
        final leftW = ((c.maxWidth - 1) * leftFrac).floorToDouble();
        final rightW = c.maxWidth - 1 - leftW;
        final colPad = c.maxWidth >= 1360 ? 34.0 : 28.0;
        return CustomPaint(
          foregroundPainter: _VerticalHairlinePainter(
            x: leftW,
            color: hairline,
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: leftW,
                child: Padding(
                  padding: EdgeInsets.only(top: 20, right: colPad),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: leftItems,
                  ),
                ),
              ),
              const SizedBox(width: 1),
              SizedBox(
                width: rightW,
                child: Padding(
                  padding: EdgeInsets.only(top: 20, left: colPad),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    children: rightItems,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildWeeklyRhythmSection(BuildContext context, _ProfileBundle b) {
    final p = b.profile;
    final s = p.stats ?? const ProfileStats(hours: 0, plays: 0);
    final wkHours = b.weekData != null
        ? rollingWeekToMonToSun(b.weekData!.days, from: b.weekData!.from)
        : s.weekHours;
    final days = (wkHours != null && wkHours.length == 7)
        ? wkHours
        : const [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0];

    final dpRaw = b.dayParts ?? s.dayParts;
    String? peakPart;
    if (dpRaw != null && dpRaw.length == 4) {
      final maxDp = dpRaw.fold<double>(0, math.max);
      if (maxDp > 0) {
        var peakIdx = 0;
        for (var i = 1; i < 4; i++) {
          if (dpRaw[i] > dpRaw[peakIdx]) peakIdx = i;
        }
        final names = [tr('Ночь'), tr('Утро'), tr('День'), tr('Вечер')];
        peakPart = names[peakIdx];
      }
    }

    final topA = s.topArtists.firstOrNull;
    final topName = topA?.$1;

    return ProfileWeeklyRhythm(
      days: days,
      playsCount: s.plays,
      peakDayPart: peakPart,
      topArtistName: topName,
      rows: 7,
      matrixHeight: 72,
      onTapWeek: b.isOwn
          ? () {
              tick();
              widget.nav.selectTab(DesktopNavTab.week);
            }
          : null,
      onTapArtist: topName != null && topName.isNotEmpty
          ? () {
              tick();
              widget.nav.openArtistView(topName);
            }
          : null,
    );
  }

  Widget _sectionHeader(
    BuildContext context, {
    required String title,
    String? metaText,
    Widget? trailing,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink3 = ink.withValues(alpha: isDark ? 0.34 : 0.44);
    return Row(
      children: [
        Text(
          title,
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w700,
            letterSpacing: -0.2,
            color: ink,
          ),
        ),
        const Spacer(),
        if (metaText != null && metaText.isNotEmpty)
          Text(
            metaText,
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              letterSpacing: 1.25,
              color: ink3,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        if (trailing != null) ...[
          if (metaText != null && metaText.isNotEmpty) const SizedBox(width: 8),
          trailing,
        ],
      ],
    );
  }

  // ── Left Column Top: Витрина (zero grey box, dynamically shrinks if few tracks!)
  Widget _buildShowcaseSection(BuildContext context, _ProfileBundle b) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.11);
    final list = (b.profile.showcase ?? const []).take(showcaseMax).toList();

    final metaStr = list.isEmpty
        ? null
        : '01 / ${list.length.toString().padLeft(2, '0')}';

    final actions = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (list.length > 1)
          IconButton(
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints.tightFor(width: 28, height: 28),
            padding: EdgeInsets.zero,
            tooltip: tr('Вперемешку'),
            onPressed: () => _playShowcase(list, startIndex: 0, shuffle: true),
            icon: Icon(Icons.shuffle_rounded, size: 15, color: ink2),
          ),
        if (b.isOwn)
          IconButton(
            visualDensity: VisualDensity.compact,
            constraints: const BoxConstraints.tightFor(width: 28, height: 28),
            padding: EdgeInsets.zero,
            tooltip: tr('Изменить витрину'),
            onPressed: () => _openShowcasePickerDialog(b),
            icon: Icon(Icons.edit_outlined, size: 15, color: ink2),
          ),
      ],
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _sectionHeader(
          context,
          title: tr('Витрина'),
          metaText: metaStr,
          trailing: (list.length > 1 || b.isOwn) ? actions : null,
        ),
        const SizedBox(height: 12),
        if (list.isEmpty)
          // Compact single-row prompt so Playlists immediately slide up with ZERO void!
          InkWell(
            onTap: () => _openShowcasePickerDialog(b),
            child: Container(
              padding: const EdgeInsets.symmetric(vertical: 12),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(color: hairline),
                  bottom: BorderSide(color: hairline),
                ),
              ),
              child: Row(
                children: [
                  Icon(Icons.push_pin_outlined, size: 16, color: ink2),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      tr('Закрепите до {n} любимых треков')
                          .replaceAll('{n}', '$showcaseMax'),
                      style: TextStyle(fontSize: 12.8, color: ink2),
                    ),
                  ),
                  Text(
                    tr('Выбрать').toUpperCase(),
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 1.1,
                      color: ink,
                    ),
                  ),
                ],
              ),
            ),
          )
        else ...[
          _ShowcaseHeroCard(
            track: list.first,
            solo: list.length == 1,
            inTest: _inTest,
            isCurrent:
                _playingKey == '${list.first.source}:${list.first.id}',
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
          for (var i = 1; i < list.length; i++) ...[
            Divider(height: 1, thickness: 1, color: hairline),
            _ShowcaseRankRow(
              rank: i + 1,
              track: list[i],
              isCurrent: _playingKey == '${list[i].source}:${list[i].id}',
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
          if (b.isOwn && list.length < showcaseMax) ...[
            Divider(height: 1, thickness: 1, color: hairline),
            _ShowcaseAddSlot(
              currentCount: list.length,
              maxCount: showcaseMax,
              onTap: () => _openShowcasePickerDialog(b),
            ),
          ],
        ],
      ],
    );
  }

  // ── Right Column Bottom: Стена (zero grey box, flat underlined input)
  Widget _buildCommentsSection(BuildContext context, _ProfileBundle b) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final ink3 = ink.withValues(alpha: isDark ? 0.34 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.11);
    final p = b.profile;
    final commentKey = p.handle.isNotEmpty ? p.handle : _cleanHandle;
    final showInput = (b.isOwn || p.canComment) && !p.commentsClosed;

    return ListenableBuilder(
      listenable: optimisticChanges,
      builder: (context, _) {
        final seenCommentIds = <int>{};
        final baseComments = <ProfileComment>[
          for (final c in [
            ...(p.comments ?? const <ProfileComment>[]),
            ..._extraComments,
          ])
            if (c.id <= 0 || seenCommentIds.add(c.id)) c,
        ];
        final comments = withOptimistic(commentKey, baseComments);
        final sendingCount = comments.where((c) => c.id < 0).length;
        final totalCount = p.commentsTotal != null
            ? math.max(comments.length, p.commentsTotal! + sendingCount)
            : comments.length;
        final countWord = plural(
          totalCount,
          'КОММЕНТАРИЙ',
          'КОММЕНТАРИЯ',
          'КОММЕНТАРИЕВ',
          'COMMENT',
          'COMMENTS',
        );

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            _sectionHeader(
              context,
              title: tr('Стена'),
              metaText: totalCount > 0 ? '$totalCount $countWord' : null,
            ),
            const SizedBox(height: 8),
            if (p.commentsClosed)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 10),
                child: Row(
                  children: [
                    Icon(Icons.comments_disabled_outlined, size: 17, color: ink3),
                    const SizedBox(width: 8),
                    Text(
                      tr('Комментарии закрыты'),
                      style: TextStyle(fontSize: 12.5, color: ink2),
                    ),
                  ],
                ),
              )
            else ...[
              if (showInput) ...[
                Container(
                  height: 38,
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(
                        color: ink.withValues(alpha: isDark ? 0.18 : 0.20),
                        width: 1,
                      ),
                    ),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: _commentCtrl,
                          focusNode: _commentFocus,
                          maxLength: 500,
                          style: TextStyle(fontSize: 12.8, color: ink),
                          textInputAction: TextInputAction.send,
                          onSubmitted: (_) => _submitComment(p),
                          decoration: InputDecoration(
                            hintText: tr('Написать комментарий…'),
                            hintStyle: TextStyle(fontSize: 12.6, color: ink3),
                            counterText: '',
                            isDense: true,
                            filled: false,
                            contentPadding: const EdgeInsets.symmetric(vertical: 8),
                            border: InputBorder.none,
                            enabledBorder: InputBorder.none,
                            focusedBorder: InputBorder.none,
                          ),
                        ),
                      ),
                      ValueListenableBuilder<TextEditingValue>(
                        valueListenable: _commentCtrl,
                        builder: (context, val, _) {
                          final enabled = val.text.trim().isNotEmpty && !_postingComment;
                          return IconButton(
                            visualDensity: VisualDensity.compact,
                            constraints: const BoxConstraints.tightFor(width: 30, height: 30),
                            padding: EdgeInsets.zero,
                            tooltip: tr('Отправить'),
                            onPressed: enabled ? () => _submitComment(p) : null,
                            icon: _postingComment
                                ? SizedBox.square(
                                    dimension: 14,
                                    child: PolyLiquidLoader(
                                      strokeWidth: 1.8,
                                      color: ink,
                                    ),
                                  )
                                : Icon(
                                    Icons.arrow_forward_rounded,
                                    size: 16,
                                    color: enabled ? ink : ink3,
                                  ),
                          );
                        },
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 6),
              ],
              if (comments.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 10),
                  child: Text(
                    tr('Пока нет комментариев — напишите первым'),
                    style: TextStyle(fontSize: 12.5, color: ink3),
                  ),
                )
              else
                Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < comments.length; i++) ...[
                      if (i > 0) Divider(height: 1, thickness: 1, color: hairline),
                      _buildCommentRow(context, comments[i]),
                    ],
                  ],
                ),
              if (p.commentsTotal != null &&
                  p.commentsTotal! + sendingCount > comments.length) ...[
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    style: TextButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                      minimumSize: Size.zero,
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      foregroundColor: ink2,
                    ),
                    onPressed: _loadingMoreComments
                        ? null
                        : () => _loadMoreComments(p),
                    child: _loadingMoreComments
                        ? SizedBox.square(
                            dimension: 14,
                            child: PolyLiquidLoader(
                              strokeWidth: 1.8,
                              color: ink,
                            ),
                          )
                        : Text(
                            tr('Показать ещё ({n})').replaceAll(
                              '{n}',
                              '${p.commentsTotal! + sendingCount - comments.length}',
                            ),
                            style: const TextStyle(fontSize: 12),
                          ),
                  ),
                ),
              ],
            ],
          ],
        );
      },
    );
  }

  Widget _buildCommentRow(BuildContext context, ProfileComment c) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.62);
    final ink3 = ink.withValues(alpha: isDark ? 0.34 : 0.44);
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
      padding: const EdgeInsets.symmetric(vertical: 10),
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
                size: 30,
                letter: letter,
              ),
            ),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Row(
                        children: [
                          Flexible(
                            child: MouseRegion(
                              cursor: canOpenAuthor
                                  ? SystemMouseCursors.click
                                  : SystemMouseCursors.basic,
                              child: GestureDetector(
                                onTap: canOpenAuthor ? openAuthor : null,
                                child: Text(
                                  c.author.name.isEmpty ? 'Poly Music' : c.author.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12.6,
                                    fontWeight: FontWeight.w600,
                                    color: ink,
                                  ),
                                ),
                              ),
                            ),
                          ),
                          if (c.author.tester) ...[
                            const SizedBox(width: 6),
                            const BetaBadge(compact: true),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    Text(
                      c.id < 0 ? tr('отправляется…') : relTime(c.at),
                      style: TextStyle(
                        fontSize: 10.5,
                        color: ink3,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                _DesktopExpandableComment(text: c.text),
              ],
            ),
          ),
          const SizedBox(width: 4),
          InkWell(
            borderRadius: BorderRadius.circular(999),
            onTap: c.id < 0
                ? null
                : () {
                    tick();
                    unawaited(toggleCommentLike(context, c, !c.liked));
                  },
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    c.liked
                        ? Icons.favorite_rounded
                        : Icons.favorite_border_rounded,
                    size: 14,
                    color: c.liked ? const Color(0xFFEF4444) : ink3,
                  ),
                  if (c.likes > 0) ...[
                    const SizedBox(width: 3),
                    Text(
                      '${c.likes}',
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w600,
                        color: c.liked ? ink : ink2,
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
              constraints: const BoxConstraints.tightFor(width: 24, height: 24),
              padding: EdgeInsets.zero,
              tooltip: tr('Удалить'),
              onPressed: () async {
                final ok = await deleteProfileComment(context, c);
                if (ok && mounted) {
                  setState(() {
                    _extraComments = _extraComments
                        .where((item) => item.id != c.id)
                        .toList();
                  });
                  await _loadProfile(refresh: true, silent: true);
                }
              },
              icon: Icon(Icons.close_rounded, size: 14, color: ink3),
            ),
        ],
      ),
    );
  }

  // ─────────────────────────────────── 3. Stats helper
  bool _hasStatsSection(_ProfileBundle b) => b.isOwn || b.profile.stats != null;

  // ─────────────────────────────────── 4. Borderless Плейлисты (zero boxes!)
  bool _hasPlaylistsSection(_ProfileBundle b) =>
      b.isOwn || (b.profile.playlists != null && b.profile.playlists!.isNotEmpty);

  Widget _buildPlaylistsSection(BuildContext context, _ProfileBundle b) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink2 = (isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214))
        .withValues(alpha: isDark ? 0.54 : 0.60);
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

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _sectionHeader(
          context,
          title: tr('Плейлисты'),
          metaText: cards.isNotEmpty ? '${tr('ВСЕ').toUpperCase()} ${cards.length}' : null,
          trailing: b.isOwn
              ? IconButton(
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(width: 26, height: 26),
                  padding: EdgeInsets.zero,
                  tooltip: tr('Новый плейлист'),
                  onPressed: () => unawaited(newPlaylistDialog(context)),
                  icon: Icon(Icons.add_rounded, size: 17, color: ink2),
                )
              : null,
        ),
        const SizedBox(height: 12),
        if (cards.isEmpty)
          Text(
            tr('Плейлистов пока нет'),
            style: TextStyle(fontSize: 12.5, color: ink2),
          )
        else
          LayoutBuilder(
            builder: (context, c) {
              final cols = (c.maxWidth / 138).floor().clamp(2, 6);
              final rows = <Widget>[];
              for (var i = 0; i < cards.length; i += cols) {
                if (i > 0) rows.add(const SizedBox(height: 16));
                rows.add(
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (var j = 0; j < cols; j++) ...[
                        if (j > 0) const SizedBox(width: 14),
                        if (i + j < cards.length)
                          Expanded(child: cards[i + j])
                        else
                          const Expanded(child: SizedBox.shrink()),
                      ],
                    ],
                  ),
                );
              }
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: rows,
              );
            },
          ),
      ],
    );
  }

  Widget _buildJoinedFooter(BuildContext context, DateTime joined) {
    final cs = Theme.of(context).colorScheme;
    final dateStr = formatLocalizedMonthYear(joined);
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

class _VerticalHairlinePainter extends CustomPainter {
  const _VerticalHairlinePainter({required this.x, required this.color});

  final double x;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.height <= 0) return;
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.0;
    canvas.drawLine(Offset(x + 0.5, 0), Offset(x + 0.5, size.height), paint);
  }

  @override
  bool shouldRepaint(covariant _VerticalHairlinePainter oldDelegate) =>
      oldDelegate.x != x || oldDelegate.color != color;
}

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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink3 = ink.withValues(alpha: isDark ? 0.36 : 0.46);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: '$count ',
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: ink,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                TextSpan(
                  text: label.toUpperCase(),
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 1.2,
                    color: ink3,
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final ink3 = ink.withValues(alpha: isDark ? 0.34 : 0.44);
    final ctaBg = ink;
    final ctaFg = isDark ? const Color(0xFF050506) : const Color(0xFFF4F3EE);
    final t = widget.track;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onPlay,
        onSecondaryTap: widget.onMenu,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          padding: const EdgeInsets.symmetric(vertical: 12),
          color: _hovered ? ink.withValues(alpha: 0.03) : Colors.transparent,
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              _TrackCoverThumb(
                url: t.artwork,
                size: 74,
                borderRadius: 5,
              ),
              const SizedBox(width: 16),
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
                        fontSize: 18.5,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.45,
                        height: 1.18,
                        color: ink,
                      ),
                    ),
                    const SizedBox(height: 3),
                    InkWell(
                      onTap: widget.onArtistTap,
                      child: Text(
                        t.artist.isEmpty ? tr('Неизвестный') : t.artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.6,
                          color: ink2,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 28,
                height: 28,
                child: (_hovered || widget.isLiked)
                    ? IconButton(
                        style: IconButton.styleFrom(
                          fixedSize: const Size.square(28),
                          minimumSize: const Size.square(28),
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
                          size: 15,
                          color: widget.isLiked ? const Color(0xFFEF4444) : ink2,
                        ),
                      )
                    : null,
              ),
              const SizedBox(width: 6),
              SizedBox(
                width: 40,
                child: Text(
                  t.durationSec > 0 ? _fmtDur(t.durationSec) : '',
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: ink3,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              const SizedBox(width: 10),
              AnimatedScale(
                scale: _hovered ? 1.06 : 1.0,
                duration: const Duration(milliseconds: 140),
                child: Material(
                  color: ctaBg,
                  shape: const CircleBorder(),
                  elevation: 0,
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: widget.onPlay,
                    child: SizedBox.square(
                      dimension: 38,
                      child: Icon(
                        widget.isPlaying
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        size: 20,
                        color: ctaFg,
                      ),
                    ),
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final ink3 = ink.withValues(alpha: isDark ? 0.34 : 0.44);
    final t = widget.track;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onPlay,
        onSecondaryTap: widget.onMenu,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          padding: const EdgeInsets.symmetric(vertical: 8),
          color: _hovered ? ink.withValues(alpha: 0.035) : Colors.transparent,
          child: Row(
            children: [
              SizedBox(
                width: 22,
                child: widget.isCurrent
                    ? Icon(
                        widget.isPlaying
                            ? Icons.graphic_eq_rounded
                            : Icons.play_arrow_rounded,
                        size: 14,
                        color: ink,
                      )
                    : (_hovered
                        ? Icon(Icons.play_arrow_rounded, size: 15, color: ink)
                        : Text(
                            widget.rank.toString().padLeft(2, '0'),
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: ink3,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          )),
              ),
              const SizedBox(width: 10),
              _TrackCoverThumb(
                url: t.artwork,
                size: 38,
                borderRadius: 4,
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
                        fontSize: 13.2,
                        fontWeight: FontWeight.w600,
                        color: ink,
                      ),
                    ),
                    const SizedBox(height: 1),
                    InkWell(
                      onTap: widget.onArtistTap,
                      child: Text(
                        t.artist.isEmpty ? tr('Неизвестный') : t.artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: ink2),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 28,
                height: 28,
                child: (widget.isLiked || _hovered)
                    ? IconButton(
                        style: IconButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          fixedSize: const Size.square(28),
                          minimumSize: const Size.square(28),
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
                          size: 15,
                          color: widget.isLiked ? const Color(0xFFEF4444) : ink2,
                        ),
                      )
                    : null,
              ),
              const SizedBox(width: 6),
              SizedBox(
                width: 40,
                child: Text(
                  t.durationSec > 0 ? _fmtDur(t.durationSec) : '',
                  textAlign: TextAlign.right,
                  style: TextStyle(
                    fontSize: 11.5,
                    color: ink3,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              const SizedBox(width: 10),
              SizedBox(
                width: 38,
                height: 28,
                child: Center(
                  child: _hovered
                      ? IconButton(
                          style: IconButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            fixedSize: const Size.square(28),
                            minimumSize: const Size.square(28),
                            padding: EdgeInsets.zero,
                          ),
                          tooltip: tr('Ещё'),
                          onPressed: widget.onMenu,
                          icon: Icon(Icons.more_horiz_rounded, size: 16, color: ink2),
                        )
                      : null,
                ),
              ),
            ],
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink3 = ink.withValues(alpha: isDark ? 0.36 : 0.46);
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 9),
          child: Row(
            children: [
              SizedBox(
                width: 22,
                child: Icon(
                  Icons.add_rounded,
                  size: 15,
                  color: _hovered ? ink : ink3,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  tr('Добавить трек на витрину'),
                  style: TextStyle(
                    fontSize: 12.2,
                    fontWeight: FontWeight.w500,
                    color: _hovered ? ink : ink3,
                  ),
                ),
              ),
              Text(
                '${widget.currentCount} / ${widget.maxCount}',
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w600,
                  color: ink3,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class DesktopEqualHeightPair extends MultiChildRenderObjectWidget {
  DesktopEqualHeightPair({
    super.key,
    required this.gap,
    required this.leftWidth,
    required this.rightWidth,
    required Widget left,
    required Widget right,
  }) : super(children: [left, right]);

  final double gap;
  final double leftWidth;
  final double rightWidth;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderEqualHeightPair(gap, leftWidth, rightWidth);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant RenderObject renderObject,
  ) {
    (renderObject as _RenderEqualHeightPair)
      ..gap = gap
      ..leftWidth = leftWidth
      ..rightWidth = rightWidth;
  }
}

class _EqualHeightPairParentData extends ContainerBoxParentData<RenderBox> {}

class _RenderEqualHeightPair extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _EqualHeightPairParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _EqualHeightPairParentData> {
  _RenderEqualHeightPair(this._gap, this._leftWidth, this._rightWidth);

  double _gap;
  double _leftWidth;
  double _rightWidth;

  set gap(double v) {
    if (_gap == v) return;
    _gap = v;
    markNeedsLayout();
  }

  set leftWidth(double v) {
    if (_leftWidth == v) return;
    _leftWidth = v;
    markNeedsLayout();
  }

  set rightWidth(double v) {
    if (_rightWidth == v) return;
    _rightWidth = v;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _EqualHeightPairParentData) {
      child.parentData = _EqualHeightPairParentData();
    }
  }

  @override
  void performLayout() {
    final left = firstChild;
    final right = left == null ? null : childAfter(left);
    if (left == null || right == null) {
      size = constraints.smallest;
      return;
    }

    left.layout(
      BoxConstraints(minWidth: _leftWidth, maxWidth: _leftWidth),
      parentUsesSize: true,
    );
    right.layout(
      BoxConstraints(minWidth: _rightWidth, maxWidth: _rightWidth),
      parentUsesSize: true,
    );

    final targetH = math.max(left.size.height, right.size.height);
    // Keep maxHeight unbounded (never BoxConstraints.tight) so neither child
    // becomes a stale relayoutBoundary when tracks are added to Витрина live.
    if (left.size.height < targetH) {
      left.layout(
        BoxConstraints(
          minWidth: _leftWidth,
          maxWidth: _leftWidth,
          minHeight: targetH,
        ),
        parentUsesSize: true,
      );
    }
    if (right.size.height < targetH) {
      right.layout(
        BoxConstraints(
          minWidth: _rightWidth,
          maxWidth: _rightWidth,
          minHeight: targetH,
        ),
        parentUsesSize: true,
      );
    }

    (left.parentData as _EqualHeightPairParentData).offset = Offset.zero;
    (right.parentData as _EqualHeightPairParentData).offset = Offset(
      _leftWidth + _gap,
      0,
    );

    size = constraints.constrain(Size(_leftWidth + _gap + _rightWidth, targetH));
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);
}

class _DesktopExpandableComment extends StatefulWidget {
  const _DesktopExpandableComment({required this.text});

  final String text;

  @override
  State<_DesktopExpandableComment> createState() =>
      _DesktopExpandableCommentState();
}

class _DesktopExpandableCommentState extends State<_DesktopExpandableComment> {
  bool _expanded = false;

  bool get _isLong {
    if (widget.text.length > 260) return true;
    return '\n'.allMatches(widget.text).length >= 4;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (!_isLong) {
      return Text(
        widget.text,
        style: const TextStyle(fontSize: 13.5, height: 1.45),
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          widget.text,
          maxLines: _expanded ? null : 4,
          overflow: _expanded ? TextOverflow.visible : TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 13.5, height: 1.45),
        ),
        const SizedBox(height: 4),
        MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            onTap: () => setState(() => _expanded = !_expanded),
            child: Text(
              _expanded ? tr('Свернуть') : tr('Показать полностью'),
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                color: cs.primary,
              ),
            ),
          ),
        ),
      ],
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final ctaBg = ink;
    final ctaFg = isDark ? const Color(0xFF050506) : const Color(0xFFF4F3EE);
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
                      ClipRRect(
                        borderRadius: BorderRadius.circular(5),
                        child: SizedBox.expand(child: widget.cover),
                      ),
                      if (widget.canPlay && widget.onPlay != null)
                        Positioned(
                          right: 7,
                          bottom: 7,
                          child: AnimatedOpacity(
                            duration: const Duration(milliseconds: 140),
                            opacity: _hovered ? 1.0 : 0.0,
                            child: IgnorePointer(
                              ignoring: !_hovered,
                              child: Material(
                                color: ctaBg,
                                elevation: 2,
                                shape: const CircleBorder(),
                                child: InkWell(
                                  customBorder: const CircleBorder(),
                                  onTap: widget.onPlay,
                                  child: SizedBox.square(
                                    dimension: 34,
                                    child: Icon(
                                      Icons.play_arrow_rounded,
                                      size: 20,
                                      color: ctaFg,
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
                  style: TextStyle(
                    fontSize: 12.6,
                    fontWeight: FontWeight.w600,
                    color: ink,
                  ),
                ),
                const SizedBox(height: 1),
                Text(
                  widget.subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: ink2),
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    if (artworks.isEmpty) {
      return ColoredBox(
        color: isDark ? const Color(0xFF14161C) : const Color(0xFFE6E4DC),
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
                Expanded(
                  child: SizedBox.expand(
                    child: artImage(artworks[0], size: 96),
                  ),
                ),
                Expanded(
                  child: SizedBox.expand(
                    child: artImage(artworks[1], size: 96),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: Row(
              children: [
                Expanded(
                  child: SizedBox.expand(
                    child: artImage(artworks[2], size: 96),
                  ),
                ),
                Expanded(
                  child: SizedBox.expand(
                    child: artImage(artworks[3], size: 96),
                  ),
                ),
              ],
            ),
          ),
        ],
      );
    }
    return SizedBox.expand(child: artImage(artworks.first, size: 192));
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final hasArt = url != null && url!.isNotEmpty;
    final bg = fallbackBg ??
        (isDark ? const Color(0xFF16181F) : const Color(0xFFE5E3DB));
    final fg = fallbackFg ?? cs.onSurface;
    final artBg = isDark ? const Color(0xFF14161C) : const Color(0xFFE6E4DC);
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
          color: hasArt ? artBg : bg,
        ),
        foregroundDecoration: BoxDecoration(
          shape: BoxShape.circle,
          border: Border.all(
            color: borderColor ??
                (isDark ? Colors.white : Colors.black).withValues(alpha: 0.09),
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final tileBg = isDark ? const Color(0xFF14161C) : const Color(0xFFE6E4DC);
    final hasArt = url != null && url!.isNotEmpty;
    final radius = BorderRadius.circular(borderRadius);
    final fallback = ColoredBox(
      color: tileBg,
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
          color: tileBg,
          borderRadius: radius,
        ),
        foregroundDecoration: BoxDecoration(
          borderRadius: radius,
          border: Border.all(
            color: (isDark ? Colors.white : Colors.black).withValues(alpha: 0.09),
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
    try {
      String? tempCropPath;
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
          if (!mounted || path == null) {
            await cleanupTempCropFile(path);
            return;
          }
          tempCropPath = path;
          bytes = await File(path).readAsBytes();
        }
        await Api.instance.uploadAvatar(bytes);
        profileVersion.value++;
      } finally {
        await cleanupTempCropFile(tempCropPath);
      }
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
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
    final prevBannerUrl = _bannerUrl;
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
        if (mounted) {
          setState(() => _bannerUrl = Api.instance.account.value?.bannerUrl);
        }
      } else {
        final path = await pickAndCrop(
          context,
          shape: CropShape.rect,
          aspectRatio: 3,
          maxWidth: 1024,
          maxHeight: 1024,
        );
        if (!mounted || path == null) {
          await cleanupTempCropFile(path);
          return;
        }
        try {
          final bytes = await File(path).readAsBytes();
          await Api.instance.uploadBanner(bytes);
          final dir = await getApplicationSupportDirectory();
          freshFile =
              '${dir.path}/banner_${DateTime.now().millisecondsSinceEpoch}.jpg';
          await File(path).copy(freshFile);
          await setSetting(key: _bannerKey, value: freshFile);
          if (mounted) {
            setState(() => _bannerUrl = Uri.file(freshFile!).toString());
          }
        } finally {
          await cleanupTempCropFile(path);
        }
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
      if (mounted) {
        setState(() {
          _bannerUrl = prevBannerUrl;
          _error = e.message;
        });
      }
    } catch (_) {
      await setSetting(key: _bannerKey, value: oldKey ?? '').catchError((_) {});
      if (freshFile != null) {
        try {
          await File(freshFile).delete();
        } catch (_) {}
      }
      if (mounted) {
        setState(() {
          _bannerUrl = prevBannerUrl;
          _error = tr('Не получилось открыть картинку');
        });
      }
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
    final prevBannerUrl = _bannerUrl;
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
      if (mounted) {
        setState(() {
          _bannerUrl = prevBannerUrl;
          _error = e.message;
        });
      }
    } catch (_) {
      await setSetting(key: _bannerKey, value: oldKey ?? '').catchError((_) {});
      if (mounted) {
        setState(() {
          _bannerUrl = prevBannerUrl;
          _error = tr('Не получилось — проверь интернет');
        });
      }
    } finally {
      if (mounted) setState(() => _uploadingMedia = false);
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    final epoch = Api.instance.sessionGeneration;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final name = _nameCtrl.text.trim();
      final username = _userCtrl.text.trim();
      final bio = _bioCtrl.text.trim();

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
          if (epoch != Api.instance.sessionGeneration) return;
          await Api.instance.refreshMe().catchError((_) => <String, dynamic>{});
        }
      }
      if (epoch != Api.instance.sessionGeneration) return;
      await setSetting(key: _bioKey, value: bio).catchError((_) {});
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final dialogBg = DesktopTokens.dialogSurface(context);
    final acc = Api.instance.account.value;
    final avatarUrl = _safeAccountAvatarUrl(acc);
    final hasBanner = _bannerUrl != null && _bannerUrl!.isNotEmpty;
    final hasAvatar = avatarUrl != null && avatarUrl.isNotEmpty;
    final letter =
        (acc?.title.isNotEmpty == true ? acc!.title : '?').characters.first.toUpperCase();

    return Theme(
      data: _opaqueProfileDialogTheme(context),
      child: Dialog(
        backgroundColor: dialogBg,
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
                            errorBuilder: (_, _, _) => ColoredBox(
                              color: isDark
                                  ? const Color(0xFF14161C)
                                  : const Color(0xFFE5E3DB),
                            ),
                          )
                        else
                          DecoratedBox(
                            decoration: BoxDecoration(
                              gradient: LinearGradient(
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                                colors: [
                                  isDark
                                      ? const Color(0xFF181B24)
                                      : const Color(0xFFE8E6DE),
                                  isDark
                                      ? const Color(0xFF0E1015)
                                      : const Color(0xFFDCD9CF),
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
                                borderColor: dialogBg,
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
                          child: Center(child: PolyLiquidLoader()),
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
                            child: PolyLiquidLoader(strokeWidth: 2),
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
        searchWithSelectedSource(query: q, source: 'soundcloud')
            .catchError((_) => <Track>[]),
        searchWithSelectedSource(query: q, source: 'youtube')
            .catchError((_) => <Track>[]),
        searchWithSelectedSource(query: q, source: 'spotify')
            .catchError((_) => <Track>[]),
      ]);
      if (!mounted || seq != _globalSeq) return;
      final sc = res[0];
      final yt = res[1];
      final sp = res[2];
      final merged = <Track>[];
      final seen = <String>{};
      final maxLen = math.max(sc.length, math.max(yt.length, sp.length));
      for (var i = 0; i < maxLen; i++) {
        for (final list in [sc, yt, sp]) {
          if (i < list.length) {
            final t = list[i];
            if (seen.add('${t.source}:${t.id}')) merged.add(t);
          }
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

  Widget _buildUnderlineTab({
    required String label,
    required bool active,
    required Color ink,
    required bool isDark,
    required VoidCallback onTap,
  }) {
    final fg = active ? ink : ink.withValues(alpha: isDark ? 0.48 : 0.54);
    return InkWell(
      onTap: onTap,
      splashFactory: NoSplash.splashFactory,
      highlightColor: Colors.transparent,
      hoverColor: Colors.transparent,
      child: Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                color: fg,
              ),
            ),
            const SizedBox(height: 8),
            AnimatedContainer(
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              height: 2.0,
              width: active ? 32.0 : 0.0,
              decoration: BoxDecoration(
                color: ink,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.10);
    final subtleFill = ink.withValues(alpha: isDark ? 0.055 : 0.045);
    final chipFill = isDark ? const Color(0xFF14161C) : const Color(0xFFE7E5DD);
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
                    color: subtleFill,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: hairline, width: 1),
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
                                        ? ink.withValues(
                                            alpha: isDark ? 0.14 : 0.10,
                                          )
                                        : chipFill,
                                    borderRadius: BorderRadius.circular(999),
                                    border: Border.all(
                                      color: i == 0
                                          ? ink.withValues(alpha: 0.36)
                                          : hairline,
                                      width: 1,
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Container(
                                        width: 20,
                                        height: 20,
                                        alignment: Alignment.center,
                                        decoration: BoxDecoration(
                                          color: ink,
                                          shape: BoxShape.circle,
                                        ),
                                        child: Text(
                                          '${i + 1}',
                                          style: TextStyle(
                                            fontSize: 11,
                                            fontWeight: FontWeight.w800,
                                            color: isDark
                                                ? const Color(0xFF000000)
                                                : const Color(0xFFFFFFFF),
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
              const SizedBox(height: 12),
              Container(
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: hairline, width: 1)),
                ),
                child: Row(
                  children: [
                    _buildUnderlineTab(
                      label: tr('Медиатека'),
                      active: _tab == 0,
                      ink: ink,
                      isDark: isDark,
                      onTap: () => _switchTab(0),
                    ),
                    const SizedBox(width: 22),
                    _buildUnderlineTab(
                      label: tr('Глобальный поиск'),
                      active: _tab == 1,
                      ink: ink,
                      isDark: isDark,
                      onTap: () => _switchTab(1),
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
                      ? tr('Найти любой трек (SoundCloud, YouTube, Spotify)…')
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
                  fillColor: subtleFill,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 14),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(999),
                    borderSide: BorderSide(color: hairline, width: 1),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(999),
                    borderSide: BorderSide(color: hairline, width: 1),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(999),
                    borderSide: BorderSide(
                      color: ink.withValues(alpha: 0.30),
                      width: 1,
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 10),
              Expanded(
                child: isGlobal && _searchingGlobal
                    ? const Center(child: PolyLiquidLoader())
                    : visible.isEmpty
                        ? Center(
                            child: !isGlobal && _loadingHistory
                                ? const PolyLiquidLoader()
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
                                      artistSourceDisplayLabel(t.source),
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
                                            color: picked ? ink : chipFill,
                                            shape: BoxShape.circle,
                                            border: picked
                                                ? null
                                                : Border.all(
                                                    color: hairline,
                                                    width: 1,
                                                  ),
                                          ),
                                          child: picked
                                              ? Text(
                                                  '${pickIdx + 1}',
                                                  style: TextStyle(
                                                    fontSize: 13,
                                                    fontWeight: FontWeight.w800,
                                                    color: isDark
                                                        ? const Color(0xFF000000)
                                                        : const Color(0xFFFFFFFF),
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
  // Split tab inside «Подписки»: 0 = Друзья, 1 = Исполнители.
  late int _followingSubTab =
      (_followingUsers.isEmpty && _artists.isNotEmpty) ? 1 : 0;

  String _query = '';
  int _searchSeq = 0;
  Timer? _debounce;
  bool _searchingRemote = false;
  List<ProfileUser> _remoteUsers = const [];
  final Set<int> _busyIds = {};
  final Set<String> _busyArtists = {};
  final Set<String> _unfollowedArtists = {};
  final Map<String, String?> _resolvedArtistAvatars = {};

  @override
  void initState() {
    super.initState();
    _prefetchMissingArtistAvatars();
  }

  void _prefetchMissingArtistAvatars() {
    if (WidgetsBinding.instance.runtimeType.toString().contains('Test')) return;
    for (final a in _artists) {
      if (a.avatar != null && a.avatar!.isNotEmpty) continue;
      final cached = _DesktopProfileViewState._artistAvatars[a.name];
      if (cached != null && cached.isNotEmpty) {
        _resolvedArtistAvatars[a.name] = cached;
        continue;
      }
      unawaited(
        lookupArtistAvatar(a.name).then((url) {
          if (url != null && url.isNotEmpty) {
            _DesktopProfileViewState._putArtistAvatar(a.name, url);
            _resolvedArtistAvatars[a.name] = url;
            if (mounted) setState(() {});
          }
        }).catchError((_) {}),
      );
    }
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _onSearchChanged(String raw) {
    final q = raw.trim();
    final seq = ++_searchSeq;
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
        if (!mounted || seq != _searchSeq) return;
        setState(() {
          _searchingRemote = false;
          _remoteUsers = found;
        });
      } catch (_) {
        if (mounted && seq == _searchSeq) {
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
    if (!ok || !mounted || _busyIds.contains(u.id)) return;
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
    if (_busyArtists.contains(key)) return;
    final wasOff = _unfollowedArtists.contains(key);
    final src = a.source.isEmpty ? 'soundcloud' : a.source;
    setState(() {
      _busyArtists.add(key);
      wasOff ? _unfollowedArtists.remove(key) : _unfollowedArtists.add(key);
    });
    try {
      await toggleArtistFollowWithServer(
        source: src,
        name: a.name,
        avatar: a.avatar,
        follow: wasOff,
      );
      widget.onMutated();
    } catch (_) {
      if (mounted) {
        setState(() {
          wasOff ? _unfollowedArtists.add(key) : _unfollowedArtists.remove(key);
        });
      }
    } finally {
      if (mounted) setState(() => _busyArtists.remove(key));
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

  Widget _socialPillBtn(
    BuildContext context, {
    required String label,
    required VoidCallback onTap,
    bool primary = false,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final bg = primary
        ? ink
        : ink.withValues(alpha: isDark ? 0.06 : 0.05);
    final fg = primary
        ? (isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF))
        : ink.withValues(alpha: 0.88);
    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(999),
        hoverColor: primary ? null : ink.withValues(alpha: 0.10),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: fg,
            ),
          ),
        ),
      ),
    );
  }

  Widget _userRow(
    ProfileUser u, {
    bool isIncoming = false,
    bool isOutgoing = false,
    bool isFriend = false,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.10);
    final modalBg = isDark ? const Color(0xFF050506) : const Color(0xFFF4F3EE);
    final busy = _busyIds.contains(u.id);
    final letter =
        (u.name.isEmpty ? '?' : u.name).characters.first.toUpperCase();

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => _openUser(u),
        borderRadius: BorderRadius.circular(8),
        hoverColor: ink.withValues(alpha: 0.04),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: hairline, width: 1)),
          ),
          child: Row(
            children: [
              Stack(
                clipBehavior: Clip.none,
                children: [
                  _ProfileCircleAvatar(
                    url: u.avatarUrl,
                    size: 38,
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
                          color: const Color(0xFF67D994),
                          shape: BoxShape.circle,
                          border: Border.all(color: modalBg, width: 2),
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            u.name.isEmpty ? 'Poly Music' : u.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.2,
                              fontWeight: FontWeight.w700,
                              color: ink,
                            ),
                          ),
                        ),
                        if (u.tester) ...[
                          const SizedBox(width: 6),
                          const BetaBadge(compact: true),
                        ],
                      ],
                    ),
                    if (u.username != null && u.username!.isNotEmpty)
                      Text(
                        '@${u.username}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.4, color: ink2),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              if (widget.bundle.isOwn && (isIncoming || isOutgoing || isFriend))
                (busy
                    ? const SizedBox.square(
                        dimension: 18,
                        child: PolyLiquidLoader(strokeWidth: 2),
                      )
                    : Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (isIncoming) ...[
                            _socialPillBtn(
                              context,
                              label: tr('Принять'),
                              primary: true,
                              onTap: () => _accept(u),
                            ),
                            const SizedBox(width: 4),
                          ],
                          IconButton(
                            visualDensity: VisualDensity.compact,
                            tooltip: isIncoming
                                ? tr('Отклонить')
                                : (isOutgoing
                                    ? tr('Отменить заявку')
                                    : tr('Удалить')),
                            onPressed: () => _removeOrDecline(
                              u,
                              isIncoming: isIncoming,
                              isOutgoing: isOutgoing,
                            ),
                            icon: Icon(Icons.close_rounded, size: 17, color: ink2),
                          ),
                        ],
                      ))
              else
                Icon(Icons.chevron_right_rounded, size: 18, color: ink2),
            ],
          ),
        ),
      ),
    );
  }

  Widget _artistRow(ProfileArtist a) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.60);
    final hairline = ink.withValues(alpha: isDark ? 0.085 : 0.10);
    final followed = !_unfollowedArtists.contains(a.name.toLowerCase());
    final letter =
        (a.name.isEmpty ? '?' : a.name).characters.first.toUpperCase();
    final avatarUrl = (a.avatar != null && a.avatar!.isNotEmpty)
        ? a.avatar
        : (_resolvedArtistAvatars[a.name] ??
            _DesktopProfileViewState._artistAvatars[a.name]);

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => _openArtist(a),
        borderRadius: BorderRadius.circular(8),
        hoverColor: ink.withValues(alpha: 0.04),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 10),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: hairline, width: 1)),
          ),
          child: Row(
            children: [
              _ProfileCircleAvatar(
                url: avatarUrl,
                size: 38,
                letter: letter,
                fallbackBg: ink.withValues(alpha: 0.08),
                fallbackFg: ink,
              ),
              const SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      a.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.2,
                        fontWeight: FontWeight.w700,
                        color: ink,
                      ),
                    ),
                    Text(
                      artistSourceDisplayLabel(a.source),
                      style: TextStyle(fontSize: 11.4, color: ink2),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              if (widget.bundle.isOwn)
                _socialPillBtn(
                  context,
                  label: followed ? tr('В подписках') : tr('Подписаться'),
                  primary: !followed,
                  onTap: () => _toggleArtistFollow(a),
                )
              else
                Icon(Icons.chevron_right_rounded, size: 18, color: ink2),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final modalBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final fieldBg = isDark
        ? Colors.white.withValues(alpha: 0.045)
        : Colors.black.withValues(alpha: 0.04);
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.60);
    final ink3 = ink.withValues(alpha: isDark ? 0.36 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.10);
    final borderCol = ink.withValues(alpha: isDark ? 0.10 : 0.10);

    final activeArtists = _artists
        .where((a) => !_unfollowedArtists.contains(a.name.toLowerCase()))
        .length;
    final followingTotal = _followingUsers.length + activeArtists;
    final title = widget.bundle.isOwn
        ? tr('Друзья и подписки')
        : (widget.bundle.profile.name.isEmpty
            ? tr('Профиль')
            : widget.bundle.profile.name);

    const socialPlasma = FlowPlasmaTarget(
      centerX: 0.86,
      centerY: 0.07,
      spread: 0.54,
      intensity: 0.64,
      paletteMix: 1.0,
      safeLeftPx: 280,
      minSafeLeft: 0.54,
      maxSafeLeft: 0.68,
    );

    return Theme(
      data: _opaqueProfileDialogTheme(context),
      child: Dialog(
        backgroundColor: modalBg,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: borderCol, width: 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 500, maxHeight: 610),
          child: Stack(
            children: [
              Positioned.fill(
                child: IgnorePointer(
                  child: FlowSurfaceCanvas(
                    mode: FlowSurfaceMode.halftoneWave,
                    isLight: !isDark,
                    plasmaTarget: socialPlasma,
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(26, 22, 26, 18),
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
                            style: TextStyle(
                              fontSize: 21,
                              fontWeight: FontWeight.w800,
                              letterSpacing: -0.55,
                              color: ink,
                            ),
                          ),
                        ),
                        Material(
                          color: ink.withValues(alpha: isDark ? 0.055 : 0.05),
                          shape: const CircleBorder(),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            onTap: () => Navigator.of(context).pop(),
                            child: SizedBox(
                              width: 30,
                              height: 30,
                              child: Icon(Icons.close_rounded, size: 15, color: ink2),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    SizedBox(
                      height: 38,
                      child: TextField(
                        controller: _searchCtrl,
                        onChanged: _onSearchChanged,
                        style: TextStyle(fontSize: 12.8, color: ink),
                        decoration: InputDecoration(
                          hintText: tr('Найти людей или подписки'),
                          hintStyle: TextStyle(fontSize: 12.4, color: ink3),
                          prefixIcon: Icon(Icons.search_rounded, size: 17, color: ink2),
                          suffixIcon: _query.isNotEmpty
                              ? IconButton(
                                  icon: Icon(Icons.close_rounded, size: 16, color: ink2),
                                  onPressed: () {
                                    _searchCtrl.clear();
                                    _onSearchChanged('');
                                  },
                                )
                              : null,
                          filled: true,
                          fillColor: fieldBg,
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(999),
                            borderSide: BorderSide(color: hairline, width: 1),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(999),
                            borderSide: BorderSide(color: hairline, width: 1),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(999),
                            borderSide: BorderSide(color: ink.withValues(alpha: 0.30), width: 1),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(height: 14),
                    if (_query.isEmpty) ...[
                      Container(
                        decoration: BoxDecoration(
                          border: Border(bottom: BorderSide(color: hairline, width: 1)),
                        ),
                        child: Row(
                          children: [
                            _SocialSegTab(
                              label: tr('Друзья'),
                              count: _friends.length,
                              active: _tab == 0,
                              onTap: () => setState(() => _tab = 0),
                            ),
                            const SizedBox(width: 20),
                            _SocialSegTab(
                              label: tr('Подписчики'),
                              count: _followers.length,
                              active: _tab == 1,
                              onTap: () => setState(() => _tab = 1),
                            ),
                            const SizedBox(width: 20),
                            _SocialSegTab(
                              label: tr('Подписки'),
                              count: followingTotal,
                              active: _tab == 2,
                              onTap: () => setState(() => _tab = 2),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 12),
                    ],
                    Expanded(
                      child: _query.isNotEmpty
                          ? _buildSearchBody(cs)
                          : _buildTabBody(cs),
                    ),
                    const SizedBox(height: 10),
                    Container(
                      padding: const EdgeInsets.only(top: 10),
                      decoration: BoxDecoration(
                        border: Border(top: BorderSide(color: hairline, width: 1)),
                      ),
                      alignment: Alignment.centerRight,
                      child: _socialPillBtn(
                        context,
                        label: tr('Закрыть'),
                        onTap: () => Navigator.of(context).pop(),
                      ),
                    ),
                  ],
                ),
              ),
            ],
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
      return const Center(child: PolyLiquidLoader());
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
        final activeArtistsCount = _artists
            .where((a) => !_unfollowedArtists.contains(a.name.toLowerCase()))
            .length;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: _FollowingSplitCard(
                    icon: Icons.people_outline_rounded,
                    label: tr('Друзья'),
                    count: _followingUsers.length,
                    selected: _followingSubTab == 0,
                    onTap: () => setState(() => _followingSubTab = 0),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: _FollowingSplitCard(
                    icon: Icons.music_note_rounded,
                    label: tr('Исполнители'),
                    count: activeArtistsCount,
                    selected: _followingSubTab == 1,
                    onTap: () => setState(() => _followingSubTab = 1),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Expanded(
              child: _followingSubTab == 0
                  ? (_followingUsers.isEmpty
                      ? Center(
                          child: Text(
                            tr('Нет подписок на друзей'),
                            style: TextStyle(color: cs.onSurfaceVariant),
                          ),
                        )
                      : ListView.builder(
                          itemCount: _followingUsers.length,
                          itemBuilder: (_, i) => _userRow(
                            _followingUsers[i],
                            isOutgoing: widget.bundle.isOwn,
                          ),
                        ))
                  : (_artists.isEmpty
                      ? Center(
                          child: Text(
                            tr('Нет подписок на исполнителей'),
                            style: TextStyle(color: cs.onSurfaceVariant),
                          ),
                        )
                      : ListView.builder(
                          itemCount: _artists.length,
                          itemBuilder: (_, i) => _artistRow(_artists[i]),
                        )),
            ),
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

class _FollowingSplitCard extends StatelessWidget {
  const _FollowingSplitCard({
    required this.icon,
    required this.label,
    required this.count,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final int count;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final bg = selected
        ? ink
        : ink.withValues(alpha: isDark ? 0.05 : 0.045);
    final fg = selected
        ? (isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF))
        : ink.withValues(alpha: isDark ? 0.62 : 0.66);
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: 14),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(999),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12.2,
                    fontWeight: FontWeight.w600,
                    color: fg,
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Text(
                '$count',
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                  color: fg.withValues(alpha: selected ? 0.72 : 0.54),
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final fg = active ? ink : ink.withValues(alpha: isDark ? 0.46 : 0.52);
    final cntFg = active
        ? ink.withValues(alpha: 0.58)
        : ink.withValues(alpha: isDark ? 0.30 : 0.36);
    return InkWell(
      onTap: onTap,
      splashFactory: NoSplash.splashFactory,
      highlightColor: Colors.transparent,
      hoverColor: Colors.transparent,
      child: Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                    letterSpacing: -0.15,
                    color: fg,
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '$count',
                  style: TextStyle(
                    fontSize: 11.2,
                    fontWeight: FontWeight.w600,
                    color: cntFg,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 9),
            AnimatedContainer(
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              height: 2.0,
              width: active ? 28.0 : 0.0,
              decoration: BoxDecoration(
                color: ink,
                borderRadius: BorderRadius.circular(2),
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

// ---------------------------------------------------------------------------
// Flow Matrix / Flow Paper Profile Header Overflow (`⋯`) Menu
// ---------------------------------------------------------------------------

class _ProfileMoreEntry {
  const _ProfileMoreEntry({
    required this.icon,
    required this.label,
    required this.onTap,
    this.enabled = true,
    this.danger = false,
  }) : isDivider = false;

  const _ProfileMoreEntry.divider()
      : isDivider = true,
        icon = null,
        label = '',
        enabled = true,
        danger = false,
        onTap = null;

  final bool isDivider;
  final IconData? icon;
  final String label;
  final bool enabled;
  final bool danger;
  final VoidCallback? onTap;
}

class _ProfileMorePopoverButton extends StatefulWidget {
  const _ProfileMorePopoverButton({
    required this.canvasBg,
    required this.entries,
  });

  final Color canvasBg;
  final List<_ProfileMoreEntry> entries;

  @override
  State<_ProfileMorePopoverButton> createState() =>
      _ProfileMorePopoverButtonState();
}

class _ProfileMorePopoverButtonState extends State<_ProfileMorePopoverButton> {
  final GlobalKey _btnKey = GlobalKey();
  OverlayEntry? _overlayEntry;
  bool _hovered = false;

  bool get _isOpen => _overlayEntry != null;

  @override
  void dispose() {
    _removeOverlay();
    super.dispose();
  }

  void _removeOverlay() {
    _overlayEntry?.remove();
    _overlayEntry = null;
  }

  void _close() {
    if (_overlayEntry != null) {
      _removeOverlay();
      if (mounted) setState(() {});
    }
  }

  void _toggle() {
    if (_isOpen) {
      _close();
      return;
    }
    tick();
    final box = _btnKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final origin = box.localToGlobal(Offset.zero);
    final size = box.size;
    final entriesSnapshot = List<_ProfileMoreEntry>.of(widget.entries);

    final entry = OverlayEntry(
      builder: (_) => _ProfileMorePopoverOverlay(
        anchorRect: origin & size,
        entries: entriesSnapshot,
        onDismiss: _close,
      ),
    );
    Overlay.of(context, rootOverlay: true).insert(entry);
    setState(() => _overlayEntry = entry);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF141416);
    final bg = _isOpen
        ? (isDark ? const Color(0xFF111318) : const Color(0xFFFFFFFF))
        : _hovered
            ? (isDark
                ? const Color(0xFF111318).withValues(alpha: 0.90)
                : const Color(0xFFFFFFFF).withValues(alpha: 0.94))
            : widget.canvasBg.withValues(alpha: isDark ? 0.56 : 0.78);
    final borderColor = ink.withValues(
      alpha: _isOpen
          ? (isDark ? 0.28 : 0.24)
          : _hovered
              ? (isDark ? 0.22 : 0.18)
              : (isDark ? 0.16 : 0.14),
    );

    return Tooltip(
      message: tr('Действия профиля'),
      waitDuration: const Duration(milliseconds: 520),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          key: _btnKey,
          behavior: HitTestBehavior.opaque,
          onTap: _toggle,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            curve: Curves.easeOutCubic,
            width: 32,
            height: 32,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: bg,
              shape: BoxShape.circle,
              border: Border.all(color: borderColor, width: 1),
            ),
            child: Icon(
              Icons.more_horiz_rounded,
              size: 17,
              color: ink.withValues(alpha: (_isOpen || _hovered) ? 0.96 : 0.84),
            ),
          ),
        ),
      ),
    );
  }
}

class _ProfileMorePopoverOverlay extends StatefulWidget {
  const _ProfileMorePopoverOverlay({
    required this.anchorRect,
    required this.entries,
    required this.onDismiss,
  });

  final Rect anchorRect;
  final List<_ProfileMoreEntry> entries;
  final VoidCallback onDismiss;

  @override
  State<_ProfileMorePopoverOverlay> createState() =>
      _ProfileMorePopoverOverlayState();
}

class _ProfileMorePopoverOverlayState extends State<_ProfileMorePopoverOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _anim;
  late final CurvedAnimation _curve;
  late final Animation<double> _fade;
  late final Animation<double> _scale;
  late final Animation<Offset> _slide;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    _anim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 160),
      reverseDuration: const Duration(milliseconds: 110),
    );
    _curve = CurvedAnimation(parent: _anim, curve: Curves.easeOutCubic);
    _fade = _curve;
    _scale = Tween<double>(begin: 0.97, end: 1.0).animate(_curve);
    _slide = Tween<Offset>(
      begin: const Offset(0, -0.03),
      end: Offset.zero,
    ).animate(_curve);
    _anim.forward();
  }

  @override
  void dispose() {
    _curve.dispose();
    _anim.dispose();
    super.dispose();
  }

  Future<void> _dismiss([VoidCallback? after]) async {
    if (_closing) return;
    _closing = true;
    try {
      await _anim.reverse();
    } catch (_) {}
    if (!mounted) return;
    widget.onDismiss();
    after?.call();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final bg = isDark ? const Color(0xFF0A0B0E) : const Color(0xFFFFFFFF);
    final border = isDark
        ? Colors.white.withValues(alpha: 0.12)
        : const Color(0xFF141416).withValues(alpha: 0.10);

    final media = MediaQuery.sizeOf(context);
    const double menuWidth = 238.0;
    final double left = (widget.anchorRect.right - menuWidth)
        .clamp(12.0, math.max(12.0, media.width - menuWidth - 12.0));
    final double top = (widget.anchorRect.bottom + 8.0)
        .clamp(12.0, math.max(12.0, media.height - 160.0));
    final double maxHeight = math.max(160.0, media.height - top - 16.0);

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () => _dismiss(),
      },
      child: Focus(
        autofocus: true,
        child: Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTap: () => _dismiss(),
                onSecondaryTap: () => _dismiss(),
              ),
            ),
            Positioned(
              left: left,
              top: top,
              width: menuWidth,
              child: FadeTransition(
                opacity: _fade,
                child: SlideTransition(
                  position: _slide,
                  child: ScaleTransition(
                    scale: _scale,
                    alignment: Alignment.topRight,
                    child: Material(
                      color: bg,
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                        side: BorderSide(color: border, width: 1),
                      ),
                      shadowColor: Colors.transparent,
                      child: Container(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(12),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black
                                  .withValues(alpha: isDark ? 0.65 : 0.12),
                              blurRadius: 24,
                              offset: const Offset(0, 10),
                            ),
                          ],
                        ),
                        child: ConstrainedBox(
                          constraints: BoxConstraints(maxHeight: maxHeight),
                          child: SingleChildScrollView(
                            padding: const EdgeInsets.all(5),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (final entry in widget.entries)
                                  if (entry.isDivider)
                                    Container(
                                      height: 1,
                                      margin: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 4,
                                      ),
                                      color: ink.withValues(
                                        alpha: isDark ? 0.08 : 0.08,
                                      ),
                                    )
                                  else
                                    _ProfileMoreMenuRow(
                                      entry: entry,
                                      isDark: isDark,
                                      ink: ink,
                                      onSelect: () {
                                        tick();
                                        _dismiss(entry.onTap);
                                      },
                                    ),
                              ],
                            ),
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
    );
  }
}

class _ProfileMoreMenuRow extends StatefulWidget {
  const _ProfileMoreMenuRow({
    required this.entry,
    required this.isDark,
    required this.ink,
    required this.onSelect,
  });

  final _ProfileMoreEntry entry;
  final bool isDark;
  final Color ink;
  final VoidCallback onSelect;

  @override
  State<_ProfileMoreMenuRow> createState() => _ProfileMoreMenuRowState();
}

class _ProfileMoreMenuRowState extends State<_ProfileMoreMenuRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.entry.enabled;
    final danger = widget.entry.danger;
    const dangerColor = Color(0xFFE25C5C);
    final baseColor = danger ? dangerColor : widget.ink;
    final hoverFill = danger
        ? dangerColor.withValues(alpha: widget.isDark ? 0.12 : 0.08)
        : (widget.isDark
            ? const Color(0xFF111318)
            : const Color(0xFF141416).withValues(alpha: 0.055));

    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) {
        if (enabled) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? widget.onSelect : null,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 100),
          height: 34,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: _hovered && enabled ? hoverFill : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            children: [
              if (widget.entry.icon != null) ...[
                Icon(
                  widget.entry.icon,
                  size: 16.5,
                  color: baseColor.withValues(
                    alpha: !enabled
                        ? 0.28
                        : danger
                            ? (_hovered ? 1.0 : 0.88)
                            : (_hovered ? 0.96 : 0.72),
                  ),
                ),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: Text(
                  widget.entry.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    color: baseColor.withValues(
                      alpha: !enabled
                          ? 0.32
                          : danger
                              ? (_hovered ? 1.0 : 0.92)
                              : (_hovered ? 1.0 : 0.90),
                    ),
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
