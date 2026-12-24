import 'dart:async';
import 'dart:convert';
import 'dart:ui' show Color;

import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/app_gradient.dart';
import 'package:poly_music/smart_wave.dart';
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/src/rust/api/library.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/sync.dart';
import 'package:poly_music/tile_order.dart';
import 'package:poly_music/wave_collections.dart';
import 'package:poly_music/wave_feedback.dart';
import 'package:poly_music/web_core.dart';

class _InMemoryLibraryCore extends WebRustCore {
  final Map<String, String> store = {};

  @override
  Future<List<Track>> crateApiLibraryFavorites() async {
    final raw = store['favorites_v1'] ?? '';
    return raw.split('\n').where((line) => line.isNotEmpty).map((line) {
      final fields = line.split('\x1f');
      return Track(
        source: fields[0],
        id: fields[1],
        title: fields[2],
        artist: fields[3],
        artwork: fields[4],
        durationSec: double.parse(fields[5]),
        url: '',
      );
    }).toList();
  }

  @override
  Future<void> crateApiLibraryLikeTracks({required List<Track> tracks}) async {
    store['favorites_v1'] = [
      for (final t in tracks) _wireTrack(t.source, t.id, t.title, t.artist),
    ].join('\n');
  }

  @override
  Future<String?> crateApiLibraryGetSetting({required String key}) async => store[key];

  @override
  Future<void> crateApiLibrarySetSetting({
    required String key,
    required String value,
  }) async {
    store[key] = value;
  }

  @override
  Future<String> crateApiLibrarySyncExport({required String key}) async =>
      switch (key) {
        'favorites' => store['favorites_v1'] ?? '',
        'playlists' => store['flutter_playlists_v1'] ?? '',
        'stats' => store['flutter_listens_v1'] ?? '',
        'history' => store['flutter_search_history_v1'] ?? '',
        'nope' => store['flutter_not_interested_v1'] ?? '',
        'followed' => store['followed_artists_v1'] ?? '',
        'banner' => store['profile_banner_v1'] ?? '',
        _ => '',
      };

  @override
  Future<void> crateApiLibrarySyncImport({
    required String key,
    required String value,
  }) async {
    switch (key) {
      case 'favorites':
        store['favorites_v1'] = value;
      case 'playlists':
        store['flutter_playlists_v1'] = value;
      case 'stats':
        store['flutter_listens_v1'] = value;
      case 'history':
        store['flutter_search_history_v1'] = value;
      case 'nope':
        store['flutter_not_interested_v1'] = value;
      case 'followed':
        store['followed_artists_v1'] = value;
      case 'banner':
        store['profile_banner_v1'] = value;
    }
  }

  @override
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async {
    final raw = store['followed_artists_v1'] ?? '';
    final out = <FollowedArtist>[];
    for (final line in raw.split('\n')) {
      if (line.trim().isEmpty) continue;
      final parts = line.split('\x1f');
      if (parts.length < 2) continue;
      out.add(FollowedArtist(
        source: parts[0],
        name: parts[1],
        avatar: parts.length >= 3 && parts[2].isNotEmpty ? parts[2] : null,
      ));
    }
    return out;
  }

  @override
  Future<String> crateApiLibraryDownloadsExport() async =>
      store['flutter_downloads_v1'] ?? '';
}

class _FakeAccountServer {
  _FakeAccountServer(this.docsByUser, this.followsByUser);

  final Map<int, Map<String, Map<String, dynamic>>> docsByUser;
  final Map<int, List<Map<String, dynamic>>> followsByUser;
  final List<(int uid, String key, String value)> putLog = [];
  final List<(int uid, String source, String name)> followLog = [];
  final List<(int uid, String source, String name)> unfollowLog = [];

  int get _currentUid => Api.instance.account.value?.id ?? 0;

  Map<String, dynamic> syncGet() {
    final uid = _currentUid;
    final docs = docsByUser[uid] ?? const {};
    return {
      'docs': {
        for (final e in docs.entries)
          e.key: Map<String, dynamic>.from(e.value),
      },
    };
  }

  int syncPut(String key, String value, int baseRev) {
    final uid = _currentUid;
    putLog.add((uid, key, value));
    final map = docsByUser.putIfAbsent(uid, () => {});
    final nextRev = ((map[key]?['rev'] as int?) ?? baseRev) + 1;
    map[key] = {'value': value, 'rev': nextRev};
    return nextRev;
  }

  Map<String, dynamic> follows() {
    final uid = _currentUid;
    final list = followsByUser[uid] ?? const [];
    return {
      'artists': [for (final a in list) Map<String, dynamic>.from(a)],
    };
  }

  Map<String, dynamic> followArtist(String source, String name, {String? avatar}) {
    final uid = _currentUid;
    followLog.add((uid, source, name));
    final list = followsByUser.putIfAbsent(uid, () => []);
    if (!list.any((a) => a['source'] == source && a['name'] == name)) {
      list.add({'source': source, 'name': name, 'avatar': avatar ?? ''});
    }
    return {'ok': true};
  }

  Map<String, dynamic> unfollowArtist(String source, String name) {
    final uid = _currentUid;
    unfollowLog.add((uid, source, name));
    followsByUser[uid]?.removeWhere((a) => a['source'] == source && a['name'] == name);
    return {'ok': true};
  }
}

String _wireTrack(String source, String id, String title, String artist) =>
    '$source\x1f$id\x1f$title\x1f$artist\x1fhttps://example.com/$id.jpg\x1f180.0';

void main() {
  late _InMemoryLibraryCore core;
  late Map<String, String> fakeSecrets;
  late int uiCacheResetCalls;

  setUpAll(() {
    core = _InMemoryLibraryCore();
    RustLib.initMock(api: core);
  });

  setUp(() async {
    core.store.clear();
    fakeSecrets = {};
    uiCacheResetCalls = 0;

    Api.instance.debugSecureRead = (k) async => fakeSecrets[k];
    Api.instance.debugSecureWrite = (k, v) async => fakeSecrets[k] = v;
    Api.instance.debugSecureDelete = (k) async => fakeSecrets.remove(k);
    Api.instance.onSessionCleared = null;
    Api.instance.onBeforeSessionStart = null;
    await Api.instance.clearSession();

    resetSyncTestingOverrides();
    TileOrder.instance.resetForTest();
    WaveFeedback.clear();
    clearDailyMixMemoryCache();
    clearWaveHubCache();
    clearLocalWaveCandidatePool();
    appGradient.value = const AppGradient();
    onResetUiMemoryCaches = () => uiCacheResetCalls++;
    wireAccountSyncHooks();
  });

  tearDown(() async {
    resetSyncTestingOverrides();
    Api.instance.onSessionCleared = null;
    Api.instance.onBeforeSessionStart = null;
    await Api.instance.clearSession();
    Api.instance.debugSecureRead = null;
    Api.instance.debugSecureWrite = null;
    Api.instance.debugSecureDelete = null;
    onResetUiMemoryCaches = null;
  });

  _FakeAccountServer makeTwoAccountServer() {
    final favA = [
      _wireTrack('soundcloud', 'a1', 'OMFG', 'Lil Peep'),
      _wireTrack('youtube', 'a2', 'Smert', 'FACE'),
    ].join('\n');
    final plA = 'p1794757158317\x1epeak\x1e${_wireTrack('soundcloud', 'a1', 'OMFG', 'Lil Peep')}';
    final followedA = 'soundcloud\x1fLil Peep\x1fhttps://example.com/peep.jpg\nyoutube\x1fFACE\x1f\n';
    final tilesA = jsonEncode({
      'order': [favTileId, 'p1794757158317'],
      'pinned': ['p1794757158317'],
      'fav': {'icon': 'bolt', 'style': 'crimson', 'cover': ''},
      'covers': {},
      'view': 'grid',
    });

    final favB = [
      _wireTrack('youtube', 'b1', 'Baryga', 'madk1d'),
      _wireTrack('soundcloud', 'b2', 'Lucid Dreams', 'Juice WRLD'),
    ].join('\n');
    final tilesB = jsonEncode({
      'order': [favTileId],
      'pinned': [],
      'fav': {'icon': 'star', 'style': 'ocean', 'cover': ''},
      'covers': {},
      'view': 'list',
    });

    return _FakeAccountServer(
      {
        1: {
          'favorites': {'value': favA, 'rev': 191},
          'playlists': {'value': plA, 'rev': 30},
          'stats': {'value': '611\n113006.5\nLil Peep\t253\nFACE\t57', 'rev': 370},
          'history': {'value': 'lil peep\nface', 'rev': 35},
          'nope': {'value': 'soundcloud:nopeA', 'rev': 4},
          'followed': {'value': followedA, 'rev': 5},
          'profile_privacy': {'value': '{"likes":"friends"}', 'rev': 2},
          'profile_showcase': {'value': '["soundcloud:a1"]', 'rev': 3},
          'tiles_layout': {'value': tilesA, 'rev': 62},
        },
        5: {
          'favorites': {'value': favB, 'rev': 38},
          'playlists': {'value': '', 'rev': 8},
          'stats': {'value': '663\n111866.7\nGOTHBOICLIQUE\t18', 'rev': 384},
          'history': {'value': 'juice wrld', 'rev': 54},
          'nope': {'value': '', 'rev': 2},
          'followed': {'value': '', 'rev': 2},
          'profile_privacy': {'value': '{"likes":"everyone"}', 'rev': 2},
          'profile_showcase': {'value': '["soundcloud:b1"]', 'rev': 2},
          'tiles_layout': {'value': tilesB, 'rev': 19},
        },
      },
      {
        1: [
          {'source': 'soundcloud', 'name': 'Lil Peep', 'avatar': 'https://example.com/peep.jpg'},
          {'source': 'youtube', 'name': 'FACE', 'avatar': ''},
        ],
        5: [],
      },
    );
  }

  void bindServer(_FakeAccountServer server) {
    debugSyncGetOverride = () async => server.syncGet();
    debugSyncPutOverride = (k, v, r) async => server.syncPut(k, v, r);
    debugFollowsOverride = () async => server.follows();
    debugFollowArtistOverride = (s, n, {avatar}) async => server.followArtist(s, n, avatar: avatar);
    debugUnfollowArtistOverride = (s, n) async => server.unfollowArtist(s, n);
    debugPutSessionThemeOverride = (_) async => {'ok': true};
  }

  test('guest edits survive restart, login and logout without cloud uploads', () async {
    final server = makeTwoAccountServer();
    bindServer(server);
    await enterGuestLibrary();
    final local = _wireTrack('local', '/music/g.mp3', 'Guest', 'Artist');
    final remote = _wireTrack('youtube', 'g2', 'Other', 'Artist');
    final playlist = 'guest1\x1eMix\x1e$remote\x1e$local';
    core.store['favorites_v1'] = '$local\n$remote';
    core.store['flutter_playlists_v1'] = playlist;
    core.store['fav_order_v1'] = 'local:/music/g.mp3\nyoutube:g2';
    await enterGuestLibrary();
    await syncNow();
    expect(core.store['favorites_v1'], '$local\n$remote');
    expect(core.store['flutter_playlists_v1'], playlist);
    await Api.instance.acceptSession('tok-b', {'id': 5, 'username': 'admin'});
    await syncNow();
    expect(server.putLog, isEmpty);
    expect(core.store['favorites_v1'], isNot(contains('Guest')));
    expect(core.store['flutter_playlists_v1'], isEmpty);
    await Api.instance.clearSession();
    await forgetSyncState();
    expect(core.store['favorites_v1'], '$local\n$remote');
    expect(core.store['flutter_playlists_v1'], playlist);
    expect(core.store['fav_order_v1'], 'local:/music/g.mp3\nyoutube:g2');

    core.store['favorites_v1'] = '';
    core.store['flutter_playlists_v1'] = '';
    await Api.instance.acceptSession('tok-a', {'id': 1});
    await Api.instance.clearSession();
    expect(core.store['favorites_v1'], isEmpty);
    expect(core.store['flutter_playlists_v1'], isEmpty);
  });

  test('Account A -> Logout -> Account B -> Logout -> Account A has ZERO cross-account contamination', () async {
    final server = makeTwoAccountServer();
    bindServer(server);

    // Device-level settings that must survive logout/account switch.
    core.store['ui_lang'] = 'ru';
    core.store['audio_master_volume'] = '0.850';
    appGradient.value = const AppGradient(
      mode: 'pinned',
      color: Color(0xFF6366F1),
      art: 'https://example.com/accountA_showcase.jpg',
      vivid: true,
    );
    core.store[gradientKey] = appGradient.value.encode();

    // 1. Sign into Account A (@Polyhrom, id=1) and sync.
    await Api.instance.acceptSession('tok-a', {'id': 1, 'username': 'Polyhrom'});
    expect(await canPublishProfileFor(1), isFalse, reason: 'Blocked before initial pull finishes');
    await syncNow();
    expect(await canPublishProfileFor(1), isTrue);
    expect(core.store['favorites_v1'], contains('Lil Peep'));
    expect(core.store['flutter_playlists_v1'], contains('p1794757158317'));
    expect(core.store['profile_showcase_v1'], '["soundcloud:a1"]');
    expect(TileOrder.instance.favIcon, 'bolt');
    expect(server.putLog, isEmpty);

    // Populate extra local-only account caches for Account A.
    core.store['listen_history_v1'] = '[{"s":"soundcloud","i":"a1"}]';
    core.store['listen_log_v1'] = '[{"s":"soundcloud","i":"a1","at":1}]';
    core.store['listen_buckets_v1'] = '{"days":{"2026-11-22":3600},"parts":[0,0,3600,0]}';
    core.store['profile_bio_v1'] = 'Polyhrom bio';
    core.store['profile_banner_v1'] = '/tmp/banner_a.jpg';
    core.store['profile_showcase_meta_v1'] = '{"soundcloud:a1":{"title":"OMFG"}}';
    core.store['playlist_share_cache'] = '{"p1794757158317":{"code":"Rh-NtP"}}';
    core.store['wave_daily_mix_daily_v1'] = '{"day":"2026-11-22","tracks":[{"s":"soundcloud","i":"a1"}]}';
    core.store['wave_cache_v1'] = '[["soundcloud","a1","OMFG","Lil Peep"]]';
    core.store['flutter_downloads_v1'] = _wireTrack('soundcloud', 'a1', 'OMFG', 'Lil Peep');
    WaveFeedback.note('soundcloud', 'a1', 'OMFG', 'Lil Peep', 'complete');

    // 2. Logout Account A.
    await Api.instance.clearSession();
    expect(Api.instance.signedIn, isFalse);
    expect(uiCacheResetCalls, greaterThanOrEqualTo(1));

    // Verify complete wipe of Account A's local data.
    expect(core.store['favorites_v1'], isEmpty);
    expect(core.store['flutter_playlists_v1'], isEmpty);
    expect(core.store['flutter_listens_v1'], isEmpty);
    expect(core.store['flutter_search_history_v1'], isEmpty);
    expect(core.store['flutter_not_interested_v1'], isEmpty);
    expect(core.store['followed_artists_v1'], isEmpty);
    expect(core.store['profile_showcase_v1'], isEmpty);
    expect(core.store['profile_showcase_meta_v1'], isEmpty);
    expect(core.store['profile_bio_v1'], isEmpty);
    expect(core.store['profile_banner_v1'], isEmpty);
    expect(core.store['playlist_share_cache'], isEmpty);
    expect(core.store['listen_history_v1'], isEmpty);
    expect(core.store['listen_log_v1'], isEmpty);
    expect(core.store['listen_buckets_v1'], isEmpty);
    expect(core.store['wave_daily_mix_daily_v1'], isEmpty);
    expect(core.store['wave_cache_v1'], isEmpty);
    expect(core.store['flutter_downloads_v1'], isEmpty);
    expect(core.store[syncOwnerAccountKey], isEmpty);
    expect(TileOrder.instance.favIcon, 'favorite');
    expect(TileOrder.instance.pinned, isEmpty);
    expect(WaveFeedback.peek(), isEmpty);

    // Device-level settings preserved; Account A's pinned showcase cover cleared.
    expect(core.store['ui_lang'], 'ru');
    expect(core.store['audio_master_volume'], '0.850');
    expect(appGradient.value.vivid, isTrue);
    expect(appGradient.value.art, isNull);

    // 3. Sign into Account B (@admin, id=5) on the SAME device.
    final origServerB = jsonEncode(server.docsByUser[5]);
    await Api.instance.acceptSession('tok-b', {'id': 5, 'username': 'admin'});
    expect(await canPublishProfileFor(5), isFalse, reason: 'Must not publish empty profile before syncNow');
    await syncNow();
    expect(await canPublishProfileFor(5), isTrue);

    // ZERO writes from Account A into Account B on the server!
    expect(server.putLog.where((e) => e.$1 == 5), isEmpty);
    expect(server.followLog.where((e) => e.$1 == 5), isEmpty);
    expect(server.unfollowLog.where((e) => e.$1 == 5), isEmpty);
    expect(jsonEncode(server.docsByUser[5]), origServerB);
    expect(server.followsByUser[5], isEmpty);

    // Local DB contains ONLY Account B's exact data.
    expect(core.store['favorites_v1'], contains('madk1d'));
    expect(core.store['favorites_v1'], isNot(contains('Lil Peep')));
    expect(core.store['flutter_playlists_v1'], isEmpty);
    expect(core.store['flutter_listens_v1'], contains('GOTHBOICLIQUE'));
    expect(core.store['flutter_listens_v1'], isNot(contains('Lil Peep')));
    expect(core.store['followed_artists_v1'], isEmpty);
    expect(core.store['profile_showcase_v1'], '["soundcloud:b1"]');
    expect(TileOrder.instance.favIcon, 'star');
    expect(TileOrder.instance.isListView, isTrue);
    expect(core.store[syncOwnerAccountKey], '5');

    // 4. Logout Account B and sign back into Account A.
    final origServerA = jsonEncode(server.docsByUser[1]);
    await Api.instance.clearSession();
    await Api.instance.acceptSession('tok-a2', {'id': 1, 'username': 'Polyhrom'});
    await syncNow();

    expect(server.putLog.where((e) => e.$1 == 1), isEmpty);
    expect(jsonEncode(server.docsByUser[1]), origServerA);
    expect(core.store['favorites_v1'], contains('Lil Peep'));
    expect(core.store['favorites_v1'], isNot(contains('madk1d')));
    expect(core.store['profile_showcase_v1'], '["soundcloud:a1"]');
    expect(TileOrder.instance.favIcon, 'bolt');
  });

  test('Legacy <=1.4.81 logout leftovers (no sync_owner_account_id) are wiped before Account B syncs', () async {
    final server = makeTwoAccountServer();
    bindServer(server);

    // Simulate exact disk state left behind by <=1.4.81 after Account A logged out:
    // sync_base_* cleared, sync_rev_* = 0, NO sync_owner_account_id_v1,
    // yet Account A's favorites/playlists/stats/followed/showcase/tiles remain!
    core.store['favorites_v1'] = server.docsByUser[1]!['favorites']!['value'] as String;
    core.store['flutter_playlists_v1'] = server.docsByUser[1]!['playlists']!['value'] as String;
    core.store['flutter_listens_v1'] = server.docsByUser[1]!['stats']!['value'] as String;
    core.store['followed_artists_v1'] = server.docsByUser[1]!['followed']!['value'] as String;
    core.store['profile_showcase_v1'] = '["soundcloud:a1"]';
    core.store['tiles_layout_v1'] = server.docsByUser[1]!['tiles_layout']!['value'] as String;
    core.store['sync_base_favorites'] = '';
    core.store['sync_rev_favorites'] = '0';

    final origServerB = jsonEncode(server.docsByUser[5]);

    // User upgrades to 1.4.82 and signs into Account B.
    await Api.instance.acceptSession('tok-b', {'id': 5, 'username': 'admin'});
    await syncNow();

    expect(server.putLog.where((e) => e.$1 == 5), isEmpty);
    expect(server.followLog.where((e) => e.$1 == 5), isEmpty);
    expect(jsonEncode(server.docsByUser[5]), origServerB);
    expect(core.store['favorites_v1'], isNot(contains('Lil Peep')));
    expect(core.store['favorites_v1'], contains('madk1d'));
    expect(core.store['profile_showcase_v1'], '["soundcloud:b1"]');
    expect(core.store['followed_artists_v1'], isEmpty);
  });

  test('Upgrading while ALREADY signed in (restore) preserves offline edits for the same account', () async {
    final server = makeTwoAccountServer();
    bindServer(server);

    final baseFav = server.docsByUser[1]!['favorites']!['value'] as String;
    final offlineAddedFav = '$baseFav\n${_wireTrack('youtube', 'offline1', 'New Offline Song', 'New Artist')}';

    // Simulate 1.4.81 already signed in as Account A with an unsynced offline like.
    fakeSecrets['poly_session_v1'] = 'tok-a-restored';
    fakeSecrets['poly_session_v1.user'] = jsonEncode({'id': 1, 'username': 'Polyhrom'});
    core.store[cachedAccountMetaKey] = jsonEncode({'id': 1, 'username': 'Polyhrom'});
    core.store['favorites_v1'] = offlineAddedFav;
    core.store['sync_base_favorites'] = baseFav;
    core.store['sync_rev_favorites'] = '191';
    core.store['flutter_playlists_v1'] = server.docsByUser[1]!['playlists']!['value'] as String;
    core.store['sync_base_playlists'] = core.store['flutter_playlists_v1']!;
    core.store['sync_rev_playlists'] = '30';
    // Note: sync_owner_account_id_v1 does NOT exist yet (legacy 1.4.81).

    debugRefreshMeOverride = ({bool refresh = false}) async => {'user': {'id': 1, 'username': 'Polyhrom'}};
    final restored = await Api.instance.restore();
    expect(restored, isTrue);
    await ensureLocalAccountOwnership(1);
    await syncNow();

    // Offline like was preserved and pushed to Account A!
    expect(core.store[syncOwnerAccountKey], '1');
    expect(server.docsByUser[1]!['favorites']!['value'], contains('offline1'));
    expect(server.putLog.where((e) => e.$1 == 1 && e.$2 == 'favorites'), isNotEmpty);
  });

  test('In-flight syncNow() for Account A aborts cleanly when user switches to Account B mid-request', () async {
    final server = makeTwoAccountServer();
    final gate = Completer<Map<String, dynamic>>();

    bindServer(server);
    // Pause Account A's syncGet mid-flight.
    var firstGet = true;
    debugSyncGetOverride = () {
      if (firstGet) {
        firstGet = false;
        return gate.future;
      }
      return Future.value(server.syncGet());
    };

    await Api.instance.acceptSession('tok-a', {'id': 1, 'username': 'Polyhrom'});
    final staleSyncFuture = syncNow();

    // Wait a microtask so staleSyncFuture enters gate.future.
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // While Account A's syncGet is hanging, user logs out and logs into Account B!
    await Api.instance.clearSession();
    await Api.instance.acceptSession('tok-b', {'id': 5, 'username': 'admin'});

    // Now the stale Account A HTTP response finally resolves!
    gate.complete({
      'docs': {
        for (final e in server.docsByUser[1]!.entries)
          e.key: Map<String, dynamic>.from(e.value),
      },
    });
    await staleSyncFuture;

    // Stale sync must NOT have written Account A's tracks into local DB or Account B's server!
    expect(core.store['favorites_v1'] ?? '', isNot(contains('Lil Peep')));
    expect(core.store['profile_showcase_v1'] ?? '', isNot(contains('soundcloud:a1')));
    expect(server.putLog.where((e) => e.$1 == 5), isEmpty);

    // Subsequent sync for Account B cleanly pulls ONLY Account B.
    await syncNow();
    expect(core.store['favorites_v1'], contains('madk1d'));
    expect(core.store['favorites_v1'], isNot(contains('Lil Peep')));
    expect(server.putLog.where((e) => e.$1 == 5), isEmpty);
  });

  test('Switching from populated Account A to brand-new empty Account C pushes ZERO data into C', () async {
    final server = makeTwoAccountServer();
    server.docsByUser[99] = {};
    server.followsByUser[99] = [];
    bindServer(server);

    await Api.instance.acceptSession('tok-a', {'id': 1, 'username': 'Polyhrom'});
    await syncNow();
    expect(core.store['favorites_v1'], contains('Lil Peep'));

    // Direct switch (even without calling clearSession first!) into brand-new Account C.
    await Api.instance.acceptSession('tok-c', {'id': 99, 'username': 'newuser'});
    await syncNow();

    expect(server.putLog.where((e) => e.$1 == 99), isEmpty);
    expect(server.followLog.where((e) => e.$1 == 99), isEmpty);
    expect(server.docsByUser[99], isEmpty);
    expect(core.store['favorites_v1'], isEmpty);
    expect(core.store['flutter_playlists_v1'], isEmpty);
    expect(core.store['profile_showcase_v1'], isEmpty);
    expect(core.store[syncOwnerAccountKey], '99');
  });

  test('Api.sessionGeneration increments on sign-in/sign-out and avatar_local never bleeds across users', () async {
    final gen0 = Api.instance.sessionGeneration;
    await Api.instance.acceptSession('tok-1', {
      'id': 1,
      'username': 'Polyhrom',
      'avatar': '/avatars/1.jpg',
    });
    final gen1 = Api.instance.sessionGeneration;
    expect(gen1, greaterThan(gen0));

    Api.instance.showAvatarNow('file:///local_avatar_user1.jpg');
    expect(Api.instance.account.value!.avatarUrl, 'file:///local_avatar_user1.jpg');

    await Api.instance.acceptSession('tok-5', {
      'id': 5,
      'username': 'admin',
      'avatar': '/avatars/5.jpg',
    });
    final gen2 = Api.instance.sessionGeneration;
    expect(gen2, greaterThan(gen1));
    expect(Api.instance.account.value!.avatarUrl, '$apiBase/avatars/5.jpg');
    expect(Api.instance.account.value!.json['avatar_local'], isNull);

    await Api.instance.clearSession();
    expect(Api.instance.sessionGeneration, greaterThan(gen2));
  });
}
