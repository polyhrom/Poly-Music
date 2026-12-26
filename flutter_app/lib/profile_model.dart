
import 'app_gradient.dart' show AppGradient;

int _idFromHandle(Object? raw) {
  if (raw is String && raw.startsWith('id:')) {
    return int.tryParse(raw.substring(3)) ?? 0;
  }
  return 0;
}

enum Vis { everyone, friends, nobody }

class ProfilePrivacy {
  final Vis activity;
  final Vis stats;
  final Vis showcase;
  final Vis playlists;
  final Vis social;
  final Vis comments;
  final Vis joined;

  const ProfilePrivacy({
    this.activity = Vis.everyone,
    this.stats = Vis.everyone,
    this.showcase = Vis.everyone,
    this.playlists = Vis.everyone,
    this.social = Vis.everyone,
    this.comments = Vis.everyone,
    this.joined = Vis.everyone,
    this.follows = Vis.everyone,
  });
  final Vis follows;

  ProfilePrivacy copyWith({
    Vis? activity,
    Vis? stats,
    Vis? showcase,
    Vis? playlists,
    Vis? social,
    Vis? comments,
    Vis? joined,
    Vis? follows,
  }) {
    return ProfilePrivacy(
      activity: activity ?? this.activity,
      stats: stats ?? this.stats,
      showcase: showcase ?? this.showcase,
      playlists: playlists ?? this.playlists,
      social: social ?? this.social,
      comments: comments ?? this.comments,
      joined: joined ?? this.joined,
      follows: follows ?? this.follows,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'activity': activity.name,
      'stats': stats.name,
      'showcase': showcase.name,
      'playlists': playlists.name,
      'social': social.name,
      'comments': comments.name,
      'joined': joined.name,
      'follows': follows.name,
    };
  }

  factory ProfilePrivacy.fromJson(Map<String, dynamic>? j) {
    if (j == null) return const ProfilePrivacy();
    return ProfilePrivacy(
      activity: _vis(j['activity']),
      stats: _vis(j['stats']),
      showcase: _vis(j['showcase']),
      playlists: _vis(j['playlists']),
      social: _vis(j['social']),
      comments: _vis(j['comments']),
      joined: _vis(j['joined']),
      follows: _vis(j['follows']),
    );
  }

  Vis of(String section) {
    switch (section) {
      case 'activity':
        return activity;
      case 'stats':
        return stats;
      case 'showcase':
        return showcase;
      case 'playlists':
        return playlists;
      case 'social':
        return social;
      case 'follows':
        return follows;
      case 'comments':
        return comments;
      case 'joined':
        return joined;
      default:
        return Vis.everyone;
    }
  }

  static Vis _vis(dynamic v) {
    if (v is String) {
      for (final e in Vis.values) {
        if (e.name == v) return e;
      }
    }
    return Vis.everyone;
  }
}

enum ActivityKind { listening, online, offline }

class ProfileTrack {
  final String source;
  final String id;
  final String title;
  final String artist;
  final String? artwork;
  final double durationSec;

  const ProfileTrack({
    required this.source,
    required this.id,
    required this.title,
    required this.artist,
    this.artwork,
    required this.durationSec,
  });

  factory ProfileTrack.fromJson(Map<String, dynamic> j) {
    return ProfileTrack(
      source: j['source'] is String ? j['source'] as String : 'local',
      id: j['id'] is String ? j['id'] as String : '',
      title: j['title'] is String ? j['title'] as String : '',
      artist: j['artist'] is String ? j['artist'] as String : '',
      artwork: j['artwork'] is String ? j['artwork'] as String : null,
      durationSec: j['duration_sec'] is num ? (j['duration_sec'] as num).toDouble() : 0,
    );
  }

  /// Parse a presence track (no duration_sec).
  factory ProfileTrack.fromPresence(Map<String, dynamic> j) {
    return ProfileTrack(
      source: j['source'] is String ? j['source'] as String : 'local',
      id: j['id'] is String ? j['id'] as String : '',
      title: j['title'] is String ? j['title'] as String : '',
      artist: j['artist'] is String ? j['artist'] as String : '',
      artwork: j['artwork'] is String ? j['artwork'] as String : null,
      durationSec: 0,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'source': source,
      'id': id,
      'title': title,
      'artist': artist,
      'artwork': artwork,
      'duration_sec': durationSec,
    };
  }
}

class ProfileActivity {
  final ActivityKind kind;
  final ProfileTrack? track;
  final DateTime? lastSeen;

  const ProfileActivity({required this.kind, this.track, this.lastSeen});

  factory ProfileActivity.fromJson(Map<String, dynamic> j) {
    final kindStr = j['kind'] is String ? j['kind'] as String : 'offline';
    final kind = ActivityKind.values.firstWhere(
      (e) => e.name == kindStr,
      orElse: () => ActivityKind.offline,
    );
    return ProfileActivity(
      kind: kind,
      track: j['track'] is Map<String, dynamic>
          ? ProfileTrack.fromJson(j['track'] as Map<String, dynamic>)
          : null,
      lastSeen: j['last_seen'] is num
          ? DateTime.fromMillisecondsSinceEpoch((j['last_seen'] as num).toInt())
          : null,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'kind': kind.name,
      'track': track?.toJson(),
      'last_seen': lastSeen?.millisecondsSinceEpoch,
    };
  }
}

class ProfilePlaylist {
  final String id;
  final String name;
  final int trackCount;
  final List<String> artworks;
  /// Code of the playlist's public snapshot (/p/<code>): visitors open and play it.
  final String? shareCode;

  const ProfilePlaylist({
    required this.id,
    required this.name,
    required this.trackCount,
    this.artworks = const [],
    this.shareCode,
  });

  factory ProfilePlaylist.fromJson(Map<String, dynamic> j) {
    return ProfilePlaylist(
      id: j['id'] is String ? j['id'] as String : '',
      name: j['name'] is String ? j['name'] as String : '',
      trackCount: j['track_count'] is num ? (j['track_count'] as num).toInt() : 0,
      artworks: j['artworks'] is List
          ? [for (final e in j['artworks'] as List) if (e is String) e]
          : const [],
      shareCode: j['share_code'] is String ? j['share_code'] as String : null,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      'track_count': trackCount,
      'artworks': artworks,
      if (shareCode != null) 'share_code': shareCode,
    };
  }
}

class ProfileUser {
  final int id;
  final String name;
  final String? username;
  final String? avatarUrl;
  final String? bannerUrl;
  final AppGradient? theme;
  final bool online;
  final bool tester;

  const ProfileUser({
    required this.id,
    required this.name,
    this.username,
    this.avatarUrl,
    this.bannerUrl,
    this.theme,
    this.online = false,
    this.tester = false,
  });

  String get handle => (username != null && username!.isNotEmpty) ? username! : (id > 0 ? 'id:$id' : '');

  factory ProfileUser.fromJson(Map<String, dynamic> j) {
    final rawUser = j['username'] is String ? j['username'] as String : null;
    return ProfileUser(
      id: j['id'] is num ? (j['id'] as num).toInt() : _idFromHandle(j['handle']),
      name: j['name'] is String ? j['name'] as String : '',
      username: (rawUser != null && rawUser.isNotEmpty) ? rawUser : null,
      avatarUrl: j['avatar_url'] is String ? j['avatar_url'] as String : null,
      bannerUrl: j['banner_url'] is String ? j['banner_url'] as String : null,
      theme: j['theme'] != null ? AppGradient.fromJson(j['theme']) : null,
      online: j['online'] == true,
      tester: j['tester'] == true,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      'username': username,
      'avatar_url': avatarUrl,
      if (bannerUrl != null) 'banner_url': bannerUrl,
      if (theme != null) 'theme': theme!.toJson(),
      'online': online,
      'tester': tester,
    };
  }
}

class ProfileComment {
  final int id;
  final ProfileUser author;
  final String text;
  final DateTime at;
  final bool canDelete;
  final int likes;
  final bool liked;

  const ProfileComment({
    required this.id,
    required this.author,
    required this.text,
    required this.at,
    this.canDelete = false,
    this.likes = 0,
    this.liked = false,
  });

  factory ProfileComment.fromJson(Map<String, dynamic> j) {
    return ProfileComment(
      id: j['id'] is num ? (j['id'] as num).toInt() : 0,
      author: ProfileUser.fromJson(
          j['author'] is Map<String, dynamic> ? j['author'] as Map<String, dynamic> : const {}),
      text: j['text'] is String ? j['text'] as String : '',
      at: DateTime.fromMillisecondsSinceEpoch(
          j['at'] is num ? (j['at'] as num).toInt() : 0),
      canDelete: j['can_delete'] == true,
      likes: j['likes'] is num ? (j['likes'] as num).toInt() : 0,
      liked: j['liked'] == true,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'author': author.toJson(),
      'text': text,
      'at': at.millisecondsSinceEpoch,
      'can_delete': canDelete,
      'likes': likes,
      'liked': liked,
    };
  }
}

class ProfileStats {
  final double hours;
  final int plays;
  final List<(String, int)> topArtists;
  final int? tracksInLibrary;
  final List<double>? weekHours;
  final List<double>? dayParts;

  const ProfileStats({
    required this.hours,
    required this.plays,
    this.topArtists = const [],
    this.tracksInLibrary,
    this.weekHours,
    this.dayParts,
  });

  ProfileStats copyWith({
    double? hours,
    int? plays,
    List<(String, int)>? topArtists,
    int? tracksInLibrary,
    List<double>? weekHours,
    List<double>? dayParts,
    bool clearTracksInLibrary = false,
    bool clearWeekHours = false,
    bool clearDayParts = false,
  }) {
    return ProfileStats(
      hours: hours ?? this.hours,
      plays: plays ?? this.plays,
      topArtists: topArtists ?? this.topArtists,
      tracksInLibrary:
          clearTracksInLibrary ? null : (tracksInLibrary ?? this.tracksInLibrary),
      weekHours: clearWeekHours ? null : (weekHours ?? this.weekHours),
      dayParts: clearDayParts ? null : (dayParts ?? this.dayParts),
    );
  }

  factory ProfileStats.fromJson(Map<String, dynamic> j) {
    return ProfileStats(
      hours: j['hours'] is num ? (j['hours'] as num).toDouble() : 0,
      plays: j['plays'] is num ? (j['plays'] as num).toInt() : 0,
      topArtists: j['top_artists'] is List
          ? [
              for (final e in j['top_artists'] as List)
                if (e is Map)
                  (
                    e['name'] is String ? e['name'] as String : '',
                    e['plays'] is num ? (e['plays'] as num).toInt() : 0,
                  ),
            ]
          : const [],
      tracksInLibrary: j['tracks_in_library'] is num ? (j['tracks_in_library'] as num).toInt() : null,
      weekHours: j['week_hours'] is List
          ? [for (final e in j['week_hours'] as List) if (e is num) e.toDouble()]
          : null,
      dayParts: j['day_parts'] is List
          ? [for (final e in j['day_parts'] as List) if (e is num) e.toDouble()]
          : null,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'hours': hours,
      'plays': plays,
      'top_artists': topArtists
          .map((e) => {'name': e.$1, 'plays': e.$2})
          .toList(),
      'tracks_in_library': tracksInLibrary,
      'week_hours': weekHours,
      'day_parts': dayParts,
    };
  }
}

/// An artist someone follows (shown in their profile; drives their «Моя волна»).
class ProfileArtist {
  final String source;
  final String name;
  final String? avatar;

  const ProfileArtist({required this.source, required this.name, this.avatar});

  factory ProfileArtist.fromJson(Map<String, dynamic> j) => ProfileArtist(
        source: j['source'] is String ? j['source'] as String : '',
        name: j['name'] is String ? j['name'] as String : '',
        avatar: j['avatar'] is String ? j['avatar'] as String : null,
      );

  Map<String, dynamic> toJson() => {'source': source, 'name': name, 'avatar': avatar};
}

enum FriendState { none, outgoing, incoming, friends }

class Profile {
  final int id;
  final String name;
  final String? username;
  final String? avatarUrl;
  final String? bannerUrl;
  final AppGradient? theme;
  final bool tester;
  final String? bio;
  final ProfileActivity? activity;
  final int? friendsCount;
  final int? followersCount;
  final int? followingCount;
  final List<ProfileTrack>? showcase;
  final ProfileStats? stats;
  final List<ProfilePlaylist>? playlists;
  final List<ProfileUser>? friends;
  final List<ProfileUser>? followers;
  final List<ProfileUser>? followingUsers;
  final List<ProfileComment>? comments;
  final int? commentsTotal;
  final bool commentsClosed;
  final bool canComment;
  final DateTime? joinedAt;
  final FriendState friendState;
  final bool following;
  final ProfileTrack? currentTrack;
  final double? currentTrackProgress;
  final List<ProfileArtist>? followedArtists;

  const Profile({
    required this.id,
    required this.name,
    this.username,
    this.avatarUrl,
    this.bannerUrl,
    this.theme,
    this.tester = false,
    this.bio,
    this.activity,
    this.friendsCount,
    this.followersCount,
    this.followingCount,
    this.showcase,
    this.stats,
    this.playlists,
    this.friends,
    this.followers,
    this.followingUsers,
    this.comments,
    this.commentsTotal,
    this.commentsClosed = false,
    this.canComment = false,
    this.joinedAt,
    this.friendState = FriendState.none,
    this.following = false,
    this.currentTrack,
    this.currentTrackProgress,
    this.followedArtists,
  });

  String get handle => (username != null && username!.isNotEmpty) ? username! : (id > 0 ? 'id:$id' : '');

  static Profile? previewFromUser(ProfileUser? u) {
    if (u == null) return null;
    return Profile(
      id: u.id,
      name: u.name,
      username: u.username,
      avatarUrl: u.avatarUrl,
      bannerUrl: u.bannerUrl,
      theme: u.theme,
      tester: u.tester,
      activity: u.online ? const ProfileActivity(kind: ActivityKind.online) : null,
    );
  }

  Profile copyWith({
    int? id,
    String? name,
    String? username,
    String? avatarUrl,
    String? bannerUrl,
    AppGradient? theme,
    bool? tester,
    String? bio,
    ProfileActivity? activity,
    int? friendsCount,
    int? followersCount,
    int? followingCount,
    List<ProfileTrack>? showcase,
    ProfileStats? stats,
    List<ProfilePlaylist>? playlists,
    List<ProfileUser>? friends,
    List<ProfileUser>? followers,
    List<ProfileUser>? followingUsers,
    List<ProfileComment>? comments,
    int? commentsTotal,
    bool? commentsClosed,
    bool? canComment,
    DateTime? joinedAt,
    FriendState? friendState,
    bool? following,
    bool clearUsername = false,
    bool clearAvatarUrl = false,
    bool clearBannerUrl = false,
    bool clearTheme = false,
    bool clearBio = false,
    bool clearActivity = false,
    bool clearFriendsCount = false,
    bool clearFollowersCount = false,
    bool clearFollowingCount = false,
    bool clearShowcase = false,
    bool clearStats = false,
    bool clearPlaylists = false,
    bool clearFriends = false,
    bool clearFollowers = false,
    bool clearFollowingUsers = false,
    bool clearComments = false,
    bool clearCommentsTotal = false,
    bool clearJoinedAt = false,
    ProfileTrack? currentTrack,
    bool clearCurrentTrack = false,
    double? currentTrackProgress,
    bool clearCurrentTrackProgress = false,
    List<ProfileArtist>? followedArtists,
    bool clearFollowedArtists = false,
  }) {
    return Profile(
      id: id ?? this.id,
      name: name ?? this.name,
      username: clearUsername ? null : (username ?? this.username),
      avatarUrl: clearAvatarUrl ? null : (avatarUrl ?? this.avatarUrl),
      bannerUrl: clearBannerUrl ? null : (bannerUrl ?? this.bannerUrl),
      theme: clearTheme ? null : (theme ?? this.theme),
      tester: tester ?? this.tester,
      bio: clearBio ? null : (bio ?? this.bio),
      activity: clearActivity ? null : (activity ?? this.activity),
      friendsCount:
          clearFriendsCount ? null : (friendsCount ?? this.friendsCount),
      followersCount:
          clearFollowersCount ? null : (followersCount ?? this.followersCount),
      followingCount:
          clearFollowingCount ? null : (followingCount ?? this.followingCount),
      showcase: clearShowcase ? null : (showcase ?? this.showcase),
      stats: clearStats ? null : (stats ?? this.stats),
      playlists: clearPlaylists ? null : (playlists ?? this.playlists),
      friends: clearFriends ? null : (friends ?? this.friends),
      followers: clearFollowers ? null : (followers ?? this.followers),
      followingUsers: clearFollowingUsers ? null : (followingUsers ?? this.followingUsers),
      comments: clearComments ? null : (comments ?? this.comments),
      commentsTotal:
          clearCommentsTotal ? null : (commentsTotal ?? this.commentsTotal),
      commentsClosed: commentsClosed ?? this.commentsClosed,
      canComment: canComment ?? this.canComment,
      joinedAt: clearJoinedAt ? null : (joinedAt ?? this.joinedAt),
      friendState: friendState ?? this.friendState,
      following: following ?? this.following,
      currentTrack: clearCurrentTrack ? null : (currentTrack ?? this.currentTrack),
      currentTrackProgress: clearCurrentTrackProgress ? null : (currentTrackProgress ?? this.currentTrackProgress),
      followedArtists: clearFollowedArtists ? null : (followedArtists ?? this.followedArtists),
    );
  }

  factory Profile.fromJson(Map<String, dynamic> j) {
    final rawUser = j['username'] is String ? j['username'] as String : null;
    return Profile(
      id: j['id'] is num ? (j['id'] as num).toInt() : _idFromHandle(j['handle']),
      name: j['name'] is String ? j['name'] as String : '',
      username: (rawUser != null && rawUser.isNotEmpty) ? rawUser : null,
      avatarUrl: j['avatar_url'] is String ? j['avatar_url'] as String : null,
      bannerUrl: j['banner_url'] is String ? j['banner_url'] as String : null,
      theme: j['theme'] != null ? AppGradient.fromJson(j['theme']) : null,
      tester: j['tester'] == true,
      bio: j['bio'] is String ? j['bio'] as String : null,
      activity: j['activity'] is Map<String, dynamic>
          ? ProfileActivity.fromJson(j['activity'] as Map<String, dynamic>)
          : null,
      friendsCount: j['friends_count'] is num ? (j['friends_count'] as num).toInt() : null,
      followersCount: j['followers_count'] is num ? (j['followers_count'] as num).toInt() : null,
      followingCount: j['following_count'] is num ? (j['following_count'] as num).toInt() : null,
      showcase: j['showcase'] is List
          ? [
              for (final e in j['showcase'] as List)
                if (e is Map<String, dynamic>) ProfileTrack.fromJson(e),
            ]
          : null,
      stats: j['stats'] is Map<String, dynamic>
          ? ProfileStats.fromJson(j['stats'] as Map<String, dynamic>)
          : null,
      playlists: j['playlists'] is List
          ? [
              for (final e in j['playlists'] as List)
                if (e is Map<String, dynamic>) ProfilePlaylist.fromJson(e),
            ]
          : null,
      friends: j['friends'] is List
          ? [
              for (final e in j['friends'] as List)
                if (e is Map<String, dynamic>) ProfileUser.fromJson(e),
            ]
          : null,
      followers: j['followers'] is List
          ? [
              for (final e in j['followers'] as List)
                if (e is Map<String, dynamic>) ProfileUser.fromJson(e),
            ]
          : null,
      followingUsers: j['following_users'] is List
          ? [
              for (final e in j['following_users'] as List)
                if (e is Map<String, dynamic>) ProfileUser.fromJson(e),
            ]
          : null,
      comments: j['comments'] is List
          ? [
              for (final e in j['comments'] as List)
                if (e is Map<String, dynamic>) ProfileComment.fromJson(e),
            ]
          : null,
      commentsTotal: j['comments_total'] is num ? (j['comments_total'] as num).toInt() : null,
      commentsClosed: j['comments_closed'] == true,
      canComment: j['can_comment'] == true,
      joinedAt: j['joined_at'] is num
          ? DateTime.fromMillisecondsSinceEpoch((j['joined_at'] as num).toInt())
          : null,
      friendState: _friendState(j['friend_state']),
      following: j['following'] is bool ? j['following'] as bool : false,
      currentTrack: j['current_track'] is Map<String, dynamic>
          ? ProfileTrack.fromPresence(j['current_track'] as Map<String, dynamic>)
          : null,
      currentTrackProgress: j['current_track_progress'] is num
          ? (j['current_track_progress'] as num).toDouble()
          : null,
      followedArtists: j['followed_artists'] is List
          ? [
              for (final e in j['followed_artists'] as List)
                if (e is Map<String, dynamic>) ProfileArtist.fromJson(e),
            ]
          : null,
    );
  }

  static FriendState _friendState(dynamic v) {
    if (v is String) {
      for (final e in FriendState.values) {
        if (e.name == v) return e;
      }
    }
    return FriendState.none;
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      if (username != null) 'username': username,
      if (avatarUrl != null) 'avatar_url': avatarUrl,
      if (bannerUrl != null) 'banner_url': bannerUrl,
      if (theme != null) 'theme': theme!.toJson(),
      'tester': tester,
      if (bio != null) 'bio': bio,
      if (activity != null) 'activity': activity!.toJson(),
      if (friendsCount != null) 'friends_count': friendsCount,
      if (followersCount != null) 'followers_count': followersCount,
      if (followingCount != null) 'following_count': followingCount,
      if (showcase != null) 'showcase': showcase!.map((e) => e.toJson()).toList(),
      if (stats != null) 'stats': stats!.toJson(),
      if (playlists != null) 'playlists': playlists!.map((e) => e.toJson()).toList(),
      if (friends != null) 'friends': friends!.map((e) => e.toJson()).toList(),
      if (followers != null) 'followers': followers!.map((e) => e.toJson()).toList(),
      if (followingUsers != null) 'following_users': followingUsers!.map((e) => e.toJson()).toList(),
      if (comments != null) 'comments': comments!.map((e) => e.toJson()).toList(),
      if (commentsTotal != null) 'comments_total': commentsTotal,
      'comments_closed': commentsClosed,
      'can_comment': canComment,
      if (joinedAt != null) 'joined_at': joinedAt!.millisecondsSinceEpoch,
      'friend_state': friendState.name,
      'following': following,
      if (currentTrack != null) 'current_track': currentTrack!.toJson(),
      if (currentTrackProgress != null) 'current_track_progress': currentTrackProgress,
      if (followedArtists != null) 'followed_artists': followedArtists!.map((e) => e.toJson()).toList(),
    };
  }

  factory Profile.demo({bool images = true}) {
    final now = DateTime(2026, 10, 11, 12, 0, 0);
    final avatar = images ? 'https://i.pravatar.cc/256?img=5' : null;

    final showcase = [
      ProfileTrack(
        source: 'local',
        id: 't1',
        title: 'Судно',
        artist: 'Molchat Doma',
        artwork: images ? 'https://picsum.photos/seed/molchat/300' : null,
        durationSec: 182,
      ),
      ProfileTrack(
        source: 'local',
        id: 't2',
        title: 'Heaven or Las Vegas',
        artist: 'Cocteau Twins',
        artwork: images ? 'https://picsum.photos/seed/cocteau/300' : null,
        durationSec: 245,
      ),
      ProfileTrack(
        source: 'local',
        id: 't3',
        title: 'Star Shopping',
        artist: 'Lil Peep',
        artwork: images ? 'https://picsum.photos/seed/lilpeep/300' : null,
        durationSec: 210,
      ),
      ProfileTrack(
        source: 'local',
        id: 't4',
        title: 'Space Song',
        artist: 'Beach House',
        artwork: images ? 'https://picsum.photos/seed/beach/300' : null,
        durationSec: 280,
      ),
      ProfileTrack(
        source: 'local',
        id: 't5',
        title: 'Weird Fishes',
        artist: 'Radiohead',
        artwork: images ? 'https://picsum.photos/seed/radiohead/300' : null,
        durationSec: 260,
      ),
    ];

    final playlists = [
      ProfilePlaylist(
        id: 'p1',
        name: 'Пост-панк',
        trackCount: 42,
        artworks: images
            ? [
                'https://picsum.photos/seed/pl1a/300',
                'https://picsum.photos/seed/pl1b/300',
                'https://picsum.photos/seed/pl1c/300',
                'https://picsum.photos/seed/pl1d/300'
              ]
            : const [],
      ),
      ProfilePlaylist(
        id: 'p2',
        name: 'Дрим-поп',
        trackCount: 35,
        artworks: images
            ? [
                'https://picsum.photos/seed/pl2a/300',
                'https://picsum.photos/seed/pl2b/300',
                'https://picsum.photos/seed/pl2c/300',
                'https://picsum.photos/seed/pl2d/300'
              ]
            : const [],
      ),
      ProfilePlaylist(
        id: 'p3',
        name: 'Ночной вайб',
        trackCount: 28,
        artworks: images
            ? [
                'https://picsum.photos/seed/pl3a/300',
                'https://picsum.photos/seed/pl3b/300',
              ]
            : const [],
      ),
      ProfilePlaylist(
        id: 'p4',
        name: 'Радио',
        trackCount: 50,
        artworks: images
            ? [
                'https://picsum.photos/seed/pl4a/300',
                'https://picsum.photos/seed/pl4b/300',
                'https://picsum.photos/seed/pl4c/300',
                'https://picsum.photos/seed/pl4d/300'
              ]
            : const [],
      ),
    ];

    final friends = [
      ProfileUser(
          id: 101,
          name: 'Марк',
          username: 'mark.wav',
          avatarUrl: images ? 'https://i.pravatar.cc/256?img=11' : null,
          online: true),
      ProfileUser(
          id: 102,
          name: 'Соня',
          username: 'sonya',
          avatarUrl: images ? 'https://i.pravatar.cc/256?img=12' : null,
          online: false),
      ProfileUser(
          id: 103,
          name: 'Дима',
          username: 'dima.wav',
          avatarUrl: images ? 'https://i.pravatar.cc/256?img=13' : null,
          online: true),
      ProfileUser(
          id: 104,
          name: 'Лена',
          username: 'lena',
          avatarUrl: images ? 'https://i.pravatar.cc/256?img=14' : null,
          online: false),
      ProfileUser(
          id: 105,
          name: 'Игорь',
          username: 'igor.wav',
          avatarUrl: images ? 'https://i.pravatar.cc/256?img=15' : null,
          online: true),
      ProfileUser(
          id: 106,
          name: 'Катя',
          username: 'katya',
          avatarUrl: images ? 'https://i.pravatar.cc/256?img=16' : null,
          online: false),
      ProfileUser(
          id: 107,
          name: 'Паша',
          username: 'pasha.wav',
          avatarUrl: images ? 'https://i.pravatar.cc/256?img=17' : null,
          online: true),
      ProfileUser(
          id: 108,
          name: 'Настя',
          username: 'nastya',
          avatarUrl: images ? 'https://i.pravatar.cc/256?img=18' : null,
          online: false),
    ];

    final comments = [
      ProfileComment(
        id: 1,
        author: friends[0],
        text: 'Классный плейлист, спасибо!',
        at: now.subtract(const Duration(minutes: 5)),
        canDelete: false,
      ),
      ProfileComment(
        id: 2,
        author: friends[1],
        text: 'Согласна, пост-панк — это жизнь',
        at: now.subtract(const Duration(hours: 3)),
        canDelete: false,
      ),
      ProfileComment(
        id: 3,
        author: friends[2],
        text: 'Мне тоже нравится Lil Peep',
        at: now.subtract(const Duration(days: 2)),
        canDelete: false,
      ),
      ProfileComment(
        id: 4,
        author: friends[3],
        text: 'Добавь ещё Radiohead',
        at: now.subtract(const Duration(days: 45)),
        canDelete: false,
      ),
    ];

    return Profile(
      id: 1,
      name: 'Алина Воронова',
      username: 'alina.wav',
      avatarUrl: avatar,
      bannerUrl: images ? 'https://picsum.photos/seed/banner/900/360' : null,
      tester: true,
      bio:
          'Люблю пост-панк и дрим-поп. По ночам слушаю Lil Peep. Музыка — это способ выдохнуть.',
      activity: ProfileActivity(
        kind: ActivityKind.listening,
        track: ProfileTrack(
          source: 'local',
          id: 'now',
          title: 'Sea of Love',
          artist: 'Cat Power',
          artwork: images ? 'https://picsum.photos/seed/catpower/300' : null,
          durationSec: 240,
        ),
      ),
      friendsCount: 23,
      followersCount: 148,
      followingCount: 61,
      showcase: showcase,
      stats: ProfileStats(
        hours: 412.5,
        plays: 6230,
        topArtists: [
          ('Molchat Doma', 850),
          ('Cocteau Twins', 620),
          ('Lil Peep', 540),
          ('Beach House', 480),
          ('Radiohead', 410),
        ],
        tracksInLibrary: 1840,
        weekHours: [1.2, 2.5, 0.8, 3.1, 2.2, 4.0, 1.6],
        dayParts: [0.32, 0.08, 0.22, 0.38],
      ),
      playlists: playlists,
      friends: friends,
      comments: comments,
      commentsTotal: 37,
      commentsClosed: false,
      canComment: true,
      joinedAt: DateTime(2026, 3, 14),
      friendState: FriendState.none,
      following: false,
    );
  }
}

Profile asSeenBy(Profile own, ProfilePrivacy p, {required bool isFriend}) {
  bool visible(Vis v) {
    switch (v) {
      case Vis.everyone:
        return true;
      case Vis.friends:
        return isFriend;
      case Vis.nobody:
        return false;
    }
  }

  final activity = visible(p.activity) ? own.activity : null;
  final stats = visible(p.stats) ? own.stats : null;
  final showcase = visible(p.showcase) ? own.showcase : null;
  final playlists = visible(p.playlists) ? own.playlists : null;

  final socialVisible = visible(p.social);
  final friends = socialVisible ? own.friends : null;
  final followers = socialVisible ? own.followers : null;
  final followingUsers = socialVisible ? own.followingUsers : null;
  final friendsCount = socialVisible ? own.friendsCount : null;
  final followersCount = socialVisible ? own.followersCount : null;
  final followingCount = socialVisible ? own.followingCount : null;

  final followsVisible = visible(p.follows);
  final followedArtists = followsVisible ? own.followedArtists : null;

  final joinedAt = visible(p.joined) ? own.joinedAt : null;

  bool commentsVisible;
  bool commentsClosed;
  List<ProfileComment>? comments;

  switch (p.comments) {
    case Vis.everyone:
      commentsVisible = true;
      commentsClosed = own.commentsClosed;
      comments = own.comments;
      break;
    case Vis.friends:
      if (isFriend) {
        commentsVisible = true;
        commentsClosed = own.commentsClosed;
        comments = own.comments;
      } else {
        commentsVisible = false;
        commentsClosed = true;
        comments = null;
      }
      break;
    case Vis.nobody:
      commentsVisible = false;
      commentsClosed = true;
      comments = null;
      break;
  }

  if (comments != null) {
    comments = comments
        .map((c) => ProfileComment(
              id: c.id,
              author: c.author,
              text: c.text,
              at: c.at,
              canDelete: false,
            ))
        .toList();
  }

  return Profile(
    id: own.id,
    name: own.name,
    username: own.username,
    avatarUrl: own.avatarUrl,
    bannerUrl: own.bannerUrl,
    theme: own.theme,
    tester: own.tester,
    bio: own.bio,
    activity: activity,
    friendsCount: friendsCount,
    followersCount: followersCount,
    followingCount: followingCount,
    showcase: showcase,
    stats: stats,
    playlists: playlists,
    friends: friends,
    followers: followers,
    followingUsers: followingUsers,
    comments: comments,
    commentsTotal: commentsVisible ? own.commentsTotal : null,
    commentsClosed: commentsClosed,
    canComment: false,
    joinedAt: joinedAt,
    friendState: isFriend ? FriendState.friends : FriendState.none,
    following: own.following,
    followedArtists: followedArtists,
  );
}

String pluralRu(int n, String one, String few, String many) {
  final n10 = n % 10;
  final n100 = n % 100;
  if (n10 == 1 && n100 != 11) return one;
  if (n10 >= 2 && n10 <= 4 && (n100 < 10 || n100 >= 20)) return few;
  return many;
}
