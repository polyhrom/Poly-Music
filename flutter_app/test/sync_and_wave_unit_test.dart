import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/profile_model.dart';
import 'package:poly_music/profile_page.dart';
import 'package:poly_music/smart_wave.dart';
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/src/rust/api/library.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/sync.dart';
import 'package:poly_music/tile_order.dart';
import 'package:poly_music/wave_feedback.dart';
import 'package:poly_music/web_core.dart';

class _FakeLibraryCore extends WebRustCore {
  final Map<String, String> settings = {};
  final List<FollowedArtist> followedList = [];
  final List<String> nopeLines = [];

  @override
  Future<String?> crateApiLibraryGetSetting({required String key}) async => settings[key];

  @override
  Future<void> crateApiLibrarySetSetting({
    required String key,
    required String value,
  }) async {
    settings[key] = value;
  }

  @override
  Future<void> crateApiLibraryNotInterested({
    required String source,
    required String id,
  }) async {
    final entry = '$source:$id';
    nopeLines.remove(entry);
    nopeLines.insert(0, entry);
  }

  @override
  Future<String> crateApiLibrarySyncExport({required String key}) async {
    if (key == 'nope') return nopeLines.join('\n');
    if (key == 'followed') {
      return followedList
          .map((a) => '${a.source}\u001f${a.name}\u001f${a.avatar ?? ''}')
          .join('\n');
    }
    return '';
  }

  @override
  Future<void> crateApiLibrarySyncImport({
    required String key,
    required String value,
  }) async {
    if (key == 'nope') {
      nopeLines
        ..clear()
        ..addAll(
          value.split('\n').map((e) => e.trim()).where((e) => e.isNotEmpty),
        );
    } else if (key == 'followed') {
      followedList.clear();
      for (final line in value.split('\n')) {
        if (line.trim().isEmpty) continue;
        final parts = line.split('\u001f');
        if (parts.length < 2) continue;
        followedList.add(
          FollowedArtist(
            source: parts[0].trim(),
            name: parts[1].trim(),
            avatar: parts.length >= 3 && parts[2].trim().isNotEmpty
                ? parts[2].trim()
                : null,
          ),
        );
      }
    }
  }

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async => const [];

  @override
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async =>
      List<FollowedArtist>.of(followedList);

  @override
  Future<bool> crateApiLibraryFollowArtist({
    required String source,
    required String name,
    String? avatar,
  }) async {
    if (!followedList.any((a) => a.source == source && a.name == name)) {
      followedList.add(FollowedArtist(source: source, name: name, avatar: avatar));
    }
    return true;
  }

  @override
  Future<bool> crateApiLibraryUnfollowArtist({
    required String source,
    required String name,
  }) async {
    followedList.removeWhere((a) => a.source == source && a.name == name);
    return false;
  }
}

void main() {
  late _FakeLibraryCore fakeCore;

  setUpAll(() {
    fakeCore = _FakeLibraryCore();
    RustLib.initMock(api: fakeCore);
  });

  setUp(() {
    fakeCore.settings.clear();
    fakeCore.followedList.clear();
    fakeCore.nopeLines.clear();
    resetSyncTestingOverrides();
    debugWaveBanTrackOverride = null;
    debugWaveBanArtistOverride = null;
    debugFetchWaveArtistSuggestionsOverride = null;
    TileOrder.instance.resetForTest();
    WaveFeedback.clear();
    waveMood.value = 0;
    waveCharacter.value = 0;
    waveDurationFilter.value = true;
    waveShowStreak.value = false;
    waveWarm.value = false;
    waveListenedCount.value = 0;
    waveMoodReady.value = false;
    waveStreak.value = const WaveStreakState();
    waveBans.value = const [];
    waveTrackBans.value = const [];
  });

  tearDown(() {
    resetSyncTestingOverrides();
    debugWaveBanTrackOverride = null;
    debugWaveBanArtistOverride = null;
    debugFetchWaveArtistSuggestionsOverride = null;
  });

  group('WaveFeedback queue semantics', () {
    test('claim/release/consume handle concurrent events without dropping or duplicating', () {
      WaveFeedback.note('youtube', 't1', 'First', 'Artist A', 'complete', listenedSec: 180);
      final batch1 = WaveFeedback.claim();
      expect(batch1.length, 1);
      expect(batch1[0]['id'], 't1');

      // Second concurrent claim before batch1 resolves returns nothing for batch1.
      expect(WaveFeedback.claim(), isEmpty);

      // An event arriving while batch1 is in flight is returned by the next claim.
      WaveFeedback.note('youtube', 't2', 'Second', 'Artist B', 'skip', listenedSec: 8);
      final batch2 = WaveFeedback.claim();
      expect(batch2.map((e) => e['id']).toList(), ['t2']);

      // Failed batch1 can be released without losing batch2's in-flight lock.
      WaveFeedback.release(batch1);
      expect(WaveFeedback.claim().map((e) => e['id']).toList(), ['t1']);

      // Consuming batch1 preserves t2 while removing t1.
      WaveFeedback.consume(batch1);
      expect(WaveFeedback.peek().map((e) => e['id']).toList(), ['t2']);
    });

    test('caps buffer at 50 events evicting oldest entries first', () {
      for (var i = 0; i < 60; i++) {
        WaveFeedback.note('soundcloud', 'id_$i', 'Title $i', 'Artist', 'complete');
      }
      final all = WaveFeedback.peek();
      expect(all.length, 50);
      expect(all.first['id'], 'id_10');
      expect(all.last['id'], 'id_59');
    });
  });

  group('smart_wave state & normalization', () {
    test('matchesArtistName normalizes case, yo/e and featuring suffixes', () {
      expect(matchesArtistName('Молчат ёжики', 'молчат ежики'), isTrue);
      expect(matchesArtistName('SALUKI feat. 104', 'saluki'), isTrue);
      expect(matchesArtistName('Lil Peep & Lil Tracy', 'Lil Peep'), isTrue);
      expect(matchesArtistName('Nirvana', 'Radiohead'), isFalse);
      expect(matchesArtistName('', 'Nirvana'), isFalse);
    });

    test('recordWaveOutcome updates streak only when inWave is true', () {
      recordWaveOutcome('complete', inWave: false);
      expect(waveStreak.value.streak, 0);

      recordWaveOutcome('complete', inWave: true);
      recordWaveOutcome('complete', inWave: true);
      expect(waveStreak.value.streak, 2);
      expect(waveStreak.value.best, 2);

      recordWaveOutcome('skip', inWave: true);
      expect(waveStreak.value.streak, 0);
      expect(waveStreak.value.best, 2);
    });

    test('applyRemoteWaveState and wave setting setters persist and update notifiers', () async {
      applyRemoteWaveState({
        'warm': true,
        'listened_count': 42,
        'mood_ready': true,
        'streak': 5,
        'streak_best': 9,
        'streak_misses': 1,
        'streak_tier': 1,
        'streak_next_at': 10,
        'bans': [
          {'ak': 'artist_a', 'name': 'Artist A'},
        ],
      });
      expect(waveWarm.value, isTrue);
      expect(waveListenedCount.value, 42);
      expect(waveMoodReady.value, isTrue);
      expect(waveStreak.value.streak, 5);
      expect(waveStreak.value.best, 9);
      expect(waveBans.value.single.name, 'Artist A');

      await setWaveMood(99);
      await setWaveCharacter(4);
      await setWaveDurationFilter(false);
      await setWaveShowStreak(true);
      expect(waveMood.value, 4);
      expect(waveCharacter.value, 4);
      await setWaveCharacter(99);
      expect(waveCharacter.value, 4);
      expect(waveDurationFilter.value, isFalse);
      expect(waveShowStreak.value, isTrue);
      expect(fakeCore.settings['wave_dur_filter_v1'], '0');
      expect(fakeCore.settings['wave_show_streak_v1'], '1');
      expect(fakeCore.settings['wave_character_v1'], '4');
    });

    test('WaveArtistSuggestion copyWith and offline shakeSmartWave work cleanly', () async {
      const s = WaveArtistSuggestion(
        name: 'SALUKI',
        ak: 'saluki',
        source: 'soundcloud',
        followed: false,
        reason: 'Похож на Скриптонит',
      );
      final updated = s.copyWith(followed: true, reason: 'Выбрано');
      expect(updated.followed, isTrue);
      expect(updated.name, 'SALUKI');
      expect(updated.reason, 'Выбрано');
      // Signed-out shakeSmartWave clears local pool and returns true without throwing
      expect(await shakeSmartWave(), isTrue);
    });

    test('canonicalWaveSongKey matches Rust cross-script & noise normalization', () {
      expect(
        canonicalWaveSongKey('Кино', 'Группа крови (Remastered 2019)'),
        'kino|gruppa krovi',
      );
      expect(
        canonicalWaveSongKey('Kino', 'Gruppa Krovi [Official Audio]'),
        'kino|gruppa krovi',
      );
      expect(
        canonicalWaveSongKey('SALUKI feat. 104', 'SALUKI - ОГНЕЙ (ft. BATO)'),
        'saluki|ogney',
      );
      expect(
        waveTrackBanKeyFor('youtube', 'vid1', 'Кино', ''),
        'id:youtube:vid1',
      );
    });

    test('banWaveTrack persists, filters cross-source duplicates with 0 artist penalty, and unbanWaveTrack restores cleanly', () async {
      final serverCalls = <Map<String, dynamic>>[];
      debugWaveBanTrackOverride = (body) async {
        serverCalls.add(body);
        if (body['unban'] == true) {
          return {'ok': true, 'track_bans': const <Map<String, dynamic>>[]};
        }
        return {
          'ok': true,
          'track_bans': [
            {
              'tk': body['tk'],
              'source': body['source'],
              'id': body['id'],
              'title': body['title'],
              'artist': body['artist'],
            },
          ],
        };
      };

      const ytTrack = Track(
        source: 'youtube',
        id: 'yt_1',
        title: 'Группа крови (Remastered)',
        artist: 'Кино',
        durationSec: 280,
        url: '',
      );
      const scDup = Track(
        source: 'soundcloud',
        id: 'sc_99',
        title: 'Gruppa Krovi [Live]',
        artist: 'Kino',
        durationSec: 282,
        url: '',
      );
      const otherBySameArtist = Track(
        source: 'youtube',
        id: 'yt_2',
        title: 'Звезда по имени Солнце',
        artist: 'Кино',
        durationSec: 225,
        url: '',
      );

      await banWaveTrack(ytTrack);
      expect(serverCalls.length, 1);
      expect(serverCalls.first['unban'], isFalse);
      expect(waveTrackBans.value.length, 1);
      expect(waveTrackBans.value.single.tk, 'kino|gruppa krovi');
      expect(fakeCore.nopeLines, contains('youtube:yt_1'));
      expect(fakeCore.settings['wave_track_bans_v1'], isNotEmpty);
      // Zero WaveFeedback dislike / artist penalty!
      expect(WaveFeedback.peek(), isEmpty);

      // Both exact ID and cross-source canonical duplicate are filtered, while other track by same artist stays!
      final filtered = await filterWaveTracks([ytTrack, scDup, otherBySameArtist]);
      expect(filtered.map((t) => t.id).toList(), ['yt_2']);

      // Unban restores track and strips source:id from local nope.
      await unbanWaveTrack(waveTrackBans.value.single);
      expect(serverCalls.length, 2);
      expect(serverCalls.last['unban'], isTrue);
      expect(waveTrackBans.value, isEmpty);
      expect(fakeCore.nopeLines, isNot(contains('youtube:yt_1')));
      final restored = await filterWaveTracks([ytTrack, scDup, otherBySameArtist]);
      expect(restored.length, 3);
    });

    test('applyRemoteWaveState parses track_bans and resetSmartWaveAccountState clears wave_track_bans_v1', () async {
      applyRemoteWaveState({
        'track_bans': [
          {
            'tk': 'radiohead|creep',
            'source': 'youtube',
            'id': 'r1',
            'title': 'Creep',
            'artist': 'Radiohead',
          },
        ],
      });
      expect(waveTrackBans.value.length, 1);
      expect(waveTrackBans.value.single.title, 'Creep');

      await resetSmartWaveAccountState();
      expect(waveTrackBans.value, isEmpty);
      expect(fakeCore.settings['wave_track_bans_v1'], '');
    });
  });

  group('TileOrder sync JSON & pinned arrangement', () {
    test('exportSyncJson and importSyncJson preserve extras, normalize colors & protect local covers', () async {
      await TileOrder.instance.setPlaylistCover('pl_local', 'file:///storage/cover.jpg');
      await TileOrder.instance.setPlaylistCover('pl_old_remote', 'https://music.polyhrome.online/avatars/old.png');

      await TileOrder.instance.importSyncJson(jsonEncode({
        'order': [favTileId, 'pl_local', 'pl_new'],
        'pinned': ['pl_local'],
        'fav': {
          'icon': 'invalid_icon',
          'style': '#00D4AA',
          'cover': 'https://music.polyhrome.online/avatars/fav.png',
        },
        'covers': {
          'pl_new': '/avatars/new.webp',
          'pl_bad': 'javascript:alert(1)',
        },
        'view': 'list',
        'desktopOnlyHint': 'keep-me',
      }));

      expect(TileOrder.instance.favIcon, 'favorite');
      expect(TileOrder.instance.favStyle, '#00d4aa');
      expect(TileOrder.instance.favCover, 'https://music.polyhrome.online/avatars/fav.png');
      expect(TileOrder.instance.playlistCover('pl_local'), 'file:///storage/cover.jpg');
      expect(TileOrder.instance.playlistCover('pl_new'), '/avatars/new.webp');
      expect(TileOrder.instance.playlistCover('pl_bad'), isNull);
      expect(TileOrder.instance.playlistCover('pl_old_remote'), isNull);
      expect(TileOrder.instance.isListView, isTrue);

      final reExported = jsonDecode(TileOrder.instance.exportSyncJson()) as Map<String, dynamic>;
      expect(reExported['desktopOnlyHint'], 'keep-me');
      expect(reExported['view'], 'list');
    });

    test('arrange keeps pinned slots stationary when new playlists arrive or tracks grow', () async {
      await TileOrder.instance.togglePin('pl_pin');
      final order1 = TileOrder.instance.arrange({
        favTileId: 5,
        'pl_pin': 3,
        'pl_b': 2,
      });
      expect(order1, [favTileId, 'pl_pin', 'pl_b']);

      // Add pl_c and grow pl_b while pl_pin stays pinned at index 1.
      final order2 = TileOrder.instance.arrange({
        favTileId: 5,
        'pl_pin': 10,
        'pl_b': 4,
        'pl_c': 1,
      });
      expect(order2[1], 'pl_pin');
      expect(order2.indexOf('pl_b') < order2.indexOf(favTileId), isTrue);
      expect(order2.contains('pl_c'), isTrue);

      // Removing a playlist prunes it from order and pinned set.
      final order3 = TileOrder.instance.arrange({favTileId: 5, 'pl_b': 4});
      expect(order3.contains('pl_pin'), isFalse);
      expect(TileOrder.instance.isPinned('pl_pin'), isFalse);
    });
  });

  group('sync.dart state guards & caching', () {
    test('runApplyingRemote maintains nested depth and resets cleanly on exception', () async {
      expect(isApplyingRemote, isFalse);
      await runApplyingRemote(() async {
        expect(isApplyingRemote, isTrue);
        runApplyingRemoteSync(() {
          expect(isApplyingRemote, isTrue);
        });
        expect(isApplyingRemote, isTrue);
      });
      expect(isApplyingRemote, isFalse);

      await expectLater(
        runApplyingRemote(() async {
          expect(isApplyingRemote, isTrue);
          throw StateError('boom');
        }),
        throwsStateError,
      );
      expect(isApplyingRemote, isFalse);
    });

    test('cacheLocalAccountMeta roundtrip and forgetSyncState resets sync revisions', () async {
      await cacheLocalAccountMeta(Account({'id': 42, 'username': 'alice', 'display_name': 'Alice'}));
      final loaded = await loadCachedAccountMeta();
      expect(loaded, isNotNull);
      expect(loaded!.id, 42);
      expect(loaded.username, 'alice');

      fakeCore.settings['sync_base_favorites'] = 'abc';
      fakeCore.settings['sync_rev_favorites'] = '12';
      fakeCore.settings['sync_rev_tiles_layout'] = '4';
      await forgetSyncState();
      expect(fakeCore.settings['sync_base_favorites'], '');
      expect(fakeCore.settings['sync_rev_favorites'], '0');
      expect(fakeCore.settings['sync_rev_tiles_layout'], '0');
      expect(await loadCachedAccountMeta(), isNull);
    });

    test('toggleArtistFollowWithServer adds and unfollows case-insensitively across sources', () async {
      await toggleArtistFollowWithServer(
        source: 'soundcloud',
        name: 'Saluki',
        avatar: 'https://i1.sndcdn.com/avatars-saluki.jpg',
        follow: true,
      );
      await toggleArtistFollowWithServer(
        source: 'youtube',
        name: 'SALUKI',
        follow: true,
      );
      expect(fakeCore.followedList.length, 2);

      await toggleArtistFollowWithServer(
        source: 'soundcloud',
        name: 'saluki',
        follow: false,
      );
      expect(fakeCore.followedList, isEmpty);
    });

    test('toggleArtistFollowWithServer(awaitServer: true) rolls back local DB on remote failure', () async {
      debugFollowArtistOverride = (s, n, {avatar}) async {
        throw ApiException('too_many_requests', null, 429);
      };
      await expectLater(
        toggleArtistFollowWithServer(
          source: 'soundcloud',
          name: 'Radiohead',
          follow: true,
          awaitServer: true,
        ),
        throwsA(isA<ApiException>()),
      );
      expect(fakeCore.followedList, isEmpty);

      // Seed local artist, then fail unfollow remotely -> must roll back local DB.
      fakeCore.followedList.add(
        const FollowedArtist(source: 'soundcloud', name: 'Radiohead'),
      );
      debugUnfollowArtistOverride = (s, n) async {
        throw ApiException('network');
      };
      await expectLater(
        toggleArtistFollowWithServer(
          source: 'soundcloud',
          name: 'Radiohead',
          follow: false,
          awaitServer: true,
        ),
        throwsA(isA<ApiException>()),
      );
      expect(fakeCore.followedList.map((a) => a.name).toList(), ['Radiohead']);
    });

    test('reconcileFollows pushes locally-added follows missing from non-empty server list', () async {
      fakeCore.followedList.addAll(const [
        FollowedArtist(source: 'soundcloud', name: 'Existing'),
        FollowedArtist(source: 'youtube', name: 'NewlyAddedLocal'),
      ]);
      final pushed = <String>[];
      debugFollowsOverride = () async => {
            'artists': [
              {'source': 'soundcloud', 'name': 'Existing', 'avatar': null},
              {'source': 'soundcloud', 'name': 'FromServer', 'avatar': null},
            ],
          };
      debugFollowArtistOverride = (s, n, {avatar}) async {
        pushed.add('$s:$n');
        return {'ok': true};
      };
      debugSyncPutOverride = (key, value, baseRev) async => baseRev + 1;

      final res = await reconcileFollowsForTest(
        prevBaseRaw: 'soundcloud\u001fExisting\u001f\n',
        localBeforeRaw:
            'soundcloud\u001fExisting\u001f\nyoutube\u001fNewlyAddedLocal\u001f\n',
      );
      expect(res.ok, isTrue);
      expect(pushed, ['youtube:NewlyAddedLocal']);
      expect(
        fakeCore.followedList.map((a) => a.name).toSet(),
        {'Existing', 'NewlyAddedLocal', 'FromServer'},
      );
    });
  });

  group('profile_page cache reconciliation', () {
    test('empty local playlists and follows do not resurrect stale cached_own_profile_v1 entries', () async {
      fakeCore.settings['cached_own_profile_v1'] = jsonEncode(const Profile(
        id: 0,
        name: 'admin',
        username: 'admin',
        playlists: [
          ProfilePlaylist(id: 'p1793308375608', name: 'face', trackCount: 1),
        ],
        followedArtists: [
          ProfileArtist(source: 'soundcloud', name: 'Ghost Artist'),
        ],
      ).toJson());

      final loaded = await loadOwnProfileForTest();
      expect(loaded.playlists, isEmpty);
      expect(loaded.followedArtists, isEmpty);

      final updatedCache = jsonDecode(fakeCore.settings['cached_own_profile_v1']!) as Map<String, dynamic>;
      expect(updatedCache['playlists'], isEmpty);
      expect(updatedCache['followed_artists'], isEmpty);
    });
  });
}
