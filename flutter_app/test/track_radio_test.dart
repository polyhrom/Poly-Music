import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:poly_music/client_catalog_utils.dart' show analyzeTrackQuery;
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/track_radio.dart';

Track _mk({
  required String id,
  String source = 'youtube',
  required String title,
  required String artist,
  double durationSec = 210.0,
}) =>
    Track(
      source: source,
      id: id,
      title: title,
      artist: artist,
      artwork: null,
      durationSec: durationSec,
      url: 'http://127.0.0.1:0/$source/$id',
    );

void main() {
  setUp(() {
    debugTrackRadioHttp = null;
    debugTrackRadioRelated = null;
    debugTrackRadioSearch = null;
    debugTrackRadioFilter = (tracks) async => tracks;
    debugTrackRadioRandom = math.Random(42);
  });

  tearDown(() {
    debugTrackRadioHttp = null;
    debugTrackRadioRelated = null;
    debugTrackRadioSearch = null;
    debugTrackRadioFilter = null;
    debugTrackRadioRandom = null;
  });

  group('isCleanRadioCandidate', () {
    final studioSeed = _mk(
      id: 'seed1',
      title: 'Midnight City',
      artist: 'M83',
      durationSec: 243.0,
    );
    final studioSeedQ = analyzeTrackQuery(studioSeed.title, studioSeed.artist);

    test('rejects remixes, slowed/sped-up, karaoke, covers, previews, and mixes for studio seeds', () {
      expect(
        isCleanRadioCandidate(
          seed: studioSeed,
          seedQ: studioSeedQ,
          cand: _mk(id: 'ok1', title: 'Kids', artist: 'MGMT'),
        ),
        isTrue,
      );
      expect(
        isCleanRadioCandidate(
          seed: studioSeed,
          seedQ: studioSeedQ,
          cand: _mk(id: 'rmx1', title: 'Kids (Club Remix)', artist: 'MGMT'),
        ),
        isFalse,
      );
      expect(
        isCleanRadioCandidate(
          seed: studioSeed,
          seedQ: studioSeedQ,
          cand: _mk(id: 'slw1', title: 'Kids (Slowed + Reverb)', artist: 'MGMT'),
        ),
        isFalse,
      );
      expect(
        isCleanRadioCandidate(
          seed: studioSeed,
          seedQ: studioSeedQ,
          cand: _mk(id: 'spd1', title: 'Kids - Sped Up', artist: 'MGMT'),
        ),
        isFalse,
      );
      expect(
        isCleanRadioCandidate(
          seed: studioSeed,
          seedQ: studioSeedQ,
          cand: _mk(id: 'nc1', title: 'Kids Nightcore', artist: 'Random'),
        ),
        isFalse,
      );
      expect(
        isCleanRadioCandidate(
          seed: studioSeed,
          seedQ: studioSeedQ,
          cand: _mk(id: 'cov1', title: 'Kids (Piano Cover)', artist: 'Pianist'),
        ),
        isFalse,
      );
      expect(
        isCleanRadioCandidate(
          seed: studioSeed,
          seedQ: studioSeedQ,
          cand: _mk(id: 'short1', title: 'Preview Track', artist: 'Artist', durationSec: 30.0),
        ),
        isFalse,
      );
      expect(
        isCleanRadioCandidate(
          seed: studioSeed,
          seedQ: studioSeedQ,
          cand: _mk(id: 'mix1', title: 'Synthwave Radio Mix', artist: 'DJ', durationSec: 3600.0),
        ),
        isFalse,
      );
    });

    test('allows remix candidates when the seed track itself is a remix', () {
      final remixSeed = _mk(
        id: 'seed_rmx',
        title: 'Midnight City (Eric Prydz Remix)',
        artist: 'M83',
      );
      final remixSeedQ = analyzeTrackQuery(remixSeed.title, remixSeed.artist);

      expect(
        isCleanRadioCandidate(
          seed: remixSeed,
          seedQ: remixSeedQ,
          cand: _mk(id: 'rmx2', title: 'Opus (Remix)', artist: 'Eric Prydz'),
        ),
        isTrue,
      );
    });
  });

  group('stratifyRelatedArtists', () {
    test('separates close genre peers from lesser-known hidden gems', () {
      final related = [
        const TrackRadioArtist(id: 1, name: 'Seed Artist', nbFan: 900000),
        const TrackRadioArtist(id: 2, name: 'Big Peer A', nbFan: 800000),
        const TrackRadioArtist(id: 3, name: 'Big Peer B', nbFan: 500000),
        const TrackRadioArtist(id: 4, name: 'Mid Peer C', nbFan: 300000),
        const TrackRadioArtist(id: 5, name: 'Indie Gem A', nbFan: 42000),
        const TrackRadioArtist(id: 6, name: 'Indie Gem B', nbFan: 12000),
        const TrackRadioArtist(id: 7, name: 'Underground Gem C', nbFan: 3500),
      ];

      final res = stratifyRelatedArtists(
        related,
        seedFans: 900000,
        seedArtistName: 'Seed Artist',
        random: math.Random(1),
      );

      // Seed artist itself must be excluded.
      expect(res.peers.any((a) => a.id == 1), isFalse);
      expect(res.gems.any((a) => a.id == 1), isFalse);

      // Smaller fan-count related artists are surfaced in gems.
      final gemIds = res.gems.map((a) => a.id).toSet();
      expect(gemIds, containsAll([5, 6, 7]));
      final peerIds = res.peers.map((a) => a.id).toSet();
      expect(peerIds, containsAll([2, 3, 4]));
    });
  });

  group('assembleRadioBatch', () {
    test('deduplicates canonical songs, caps artists, and avoids consecutive same-artist tracks', () {
      final seed = _mk(id: 's0', title: 'Intro Song', artist: 'Alpha');
      final batch = assembleRadioBatch(
        seed: seed,
        ytTracks: [
          _mk(id: 'y1', title: 'Another Alpha Song', artist: 'Alpha'),
          _mk(id: 'y2', title: 'Third Alpha Song', artist: 'Alpha'),
          _mk(id: 'y3', title: 'Song One', artist: 'Beta'),
          _mk(id: 'y4', title: 'Song Two', artist: 'Beta'),
          _mk(id: 'y5', title: 'Song Three', artist: 'Beta'),
        ],
        peerTracks: [
          // Duplicate of y3 on SoundCloud -> must be deduplicated canonically.
          _mk(id: 'sc_dup', source: 'soundcloud', title: 'Song One', artist: 'Beta'),
          _mk(id: 'p1', title: 'Peer Track', artist: 'Gamma'),
        ],
        gemTracks: [
          _mk(id: 'g1', title: 'Hidden Gem 1', artist: 'Delta'),
          _mk(id: 'g2', title: 'Hidden Gem 2', artist: 'Epsilon'),
        ],
        emittedIds: {'youtube:s0'},
        emittedSongKeys: {'alpha|intro song'},
        artistEmittedTotal: <String, int>{},
      );

      // Seed artist capped to 1, and not placed immediately first after seed.
      final alphaCount = batch.where((t) => t.artist == 'Alpha').length;
      expect(alphaCount, lessThanOrEqualTo(1));
      expect(batch.first.artist, isNot('Alpha'));

      // Beta capped to 2 and canonical duplicate sc_dup rejected.
      expect(batch.where((t) => t.artist == 'Beta').length, 2);
      expect(batch.any((t) => t.id == 'sc_dup'), isFalse);

      // Hidden gems are blended into the queue.
      expect(batch.any((t) => t.artist == 'Delta'), isTrue);
      expect(batch.any((t) => t.artist == 'Epsilon'), isTrue);

      // No two adjacent tracks share the same artist.
      for (var i = 1; i < batch.length; i++) {
        expect(batch[i].artist, isNot(batch[i - 1].artist));
      }
    });
  });

  group('TrackRadioSession isolation & discovery', () {
    test('second Track Radio on a different genre never includes tracks from the first genre', () async {
      debugTrackRadioHttp = MockClient((req) async {
        final path = req.url.path;
        final q = req.url.queryParameters['q'] ?? '';
        if (path == '/search') {
          if (q.contains('Metallica')) {
            return http.Response(
              jsonEncode({
                'data': [
                  {
                    'title': 'Master of Puppets',
                    'artist': {'id': 100, 'name': 'Metallica'},
                  },
                ],
              }),
              200,
            );
          }
          if (q.contains('Daft Punk')) {
            return http.Response(
              jsonEncode({
                'data': [
                  {
                    'title': 'Voyager',
                    'artist': {'id': 200, 'name': 'Daft Punk'},
                  },
                ],
              }),
              200,
            );
          }
        }
        if (path == '/artist/100') {
          return http.Response(jsonEncode({'id': 100, 'nb_fan': 5000000}), 200);
        }
        if (path == '/artist/100/related') {
          return http.Response(
            jsonEncode({
              'data': [
                {'id': 101, 'name': 'Megadeth', 'nb_fan': 1800000},
                {'id': 102, 'name': 'Power Trip', 'nb_fan': 65000},
              ],
            }),
            200,
          );
        }
        if (path == '/artist/100/radio') {
          return http.Response(jsonEncode({'data': []}), 200);
        }
        if (path == '/artist/101/top') {
          return http.Response(
            jsonEncode({
              'data': [
                {
                  'title': 'Holy Wars',
                  'duration': 392,
                  'artist': {'name': 'Megadeth'},
                },
              ],
            }),
            200,
          );
        }
        if (path == '/artist/102/top') {
          return http.Response(
            jsonEncode({
              'data': [
                {
                  'title': 'Executioners Tax',
                  'duration': 225,
                  'artist': {'name': 'Power Trip'},
                },
              ],
            }),
            200,
          );
        }
        if (path == '/artist/200') {
          return http.Response(jsonEncode({'id': 200, 'nb_fan': 4000000}), 200);
        }
        if (path == '/artist/200/related') {
          return http.Response(
            jsonEncode({
              'data': [
                {'id': 201, 'name': 'Justice', 'nb_fan': 900000},
                {'id': 202, 'name': 'Breakbot', 'nb_fan': 120000},
                {'id': 203, 'name': 'Lifelike', 'nb_fan': 18000},
              ],
            }),
            200,
          );
        }
        if (path == '/artist/200/radio') {
          return http.Response(jsonEncode({'data': []}), 200);
        }
        if (path == '/artist/201/top') {
          return http.Response(
            jsonEncode({
              'data': [
                {
                  'title': 'Genesis',
                  'duration': 234,
                  'artist': {'name': 'Justice'},
                },
              ],
            }),
            200,
          );
        }
        if (path == '/artist/202/top') {
          return http.Response(
            jsonEncode({
              'data': [
                {
                  'title': 'Baby Im Yours',
                  'duration': 215,
                  'artist': {'name': 'Breakbot'},
                },
              ],
            }),
            200,
          );
        }
        if (path == '/artist/203/top') {
          return http.Response(
            jsonEncode({
              'data': [
                {
                  'title': 'So Electric',
                  'duration': 240,
                  'artist': {'name': 'Lifelike'},
                },
              ],
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'data': []}), 200);
      });

      debugTrackRadioRelated = (source, id) async {
        if (id == 'yt_metal') {
          return [
            _mk(id: 'm1', title: 'Raining Blood', artist: 'Slayer'),
            _mk(id: 'm2', title: 'Peace Sells', artist: 'Megadeth'),
          ];
        }
        if (id == 'yt_house') {
          return [
            _mk(id: 'h1', title: 'Music Sounds Better With You', artist: 'Stardust'),
            _mk(id: 'h2', title: 'Lady Hear Me Tonight', artist: 'Modjo'),
            _mk(id: 'h_bad', title: 'Lady Hear Me Tonight (Slowed + Reverb)', artist: 'Modjo'),
          ];
        }
        return const <Track>[];
      };

      debugTrackRadioSearch = (query, source) async {
        if (query.contains('Power Trip')) {
          return [_mk(id: 'yt_pt', title: 'Executioners Tax', artist: 'Power Trip', durationSec: 225)];
        }
        if (query.contains('Megadeth')) {
          return [_mk(id: 'yt_md', title: 'Holy Wars', artist: 'Megadeth', durationSec: 392)];
        }
        if (query.contains('Justice')) {
          return [_mk(id: 'yt_ju', title: 'Genesis', artist: 'Justice', durationSec: 234)];
        }
        if (query.contains('Breakbot')) {
          return [_mk(id: 'yt_bb', title: 'Baby Im Yours', artist: 'Breakbot', durationSec: 215)];
        }
        if (query.contains('Lifelike')) {
          return [_mk(id: 'yt_ll', title: 'So Electric', artist: 'Lifelike', durationSec: 240)];
        }
        return const <Track>[];
      };

      // Session 1: Thrash Metal
      final metalSeed = _mk(id: 'yt_metal', title: 'Master of Puppets', artist: 'Metallica');
      final metalRadio = createTrackRadioSession(metalSeed);
      final metalBatch = await metalRadio.initialBatch();
      expect(metalBatch.map((t) => t.artist), contains('Slayer'));
      expect(metalBatch.map((t) => t.artist), contains('Power Trip'));

      // Session 2: French House — must have ZERO tracks from Session 1!
      final houseSeed = _mk(id: 'yt_house', title: 'Voyager', artist: 'Daft Punk');
      final houseRadio = createTrackRadioSession(houseSeed);
      final houseBatch = await houseRadio.initialBatch();

      final houseArtists = houseBatch.map((t) => t.artist).toSet();
      expect(houseArtists, contains('Stardust'));
      expect(houseArtists, contains('Lifelike')); // lesser-known hidden gem!
      expect(houseArtists, isNot(contains('Slayer')));
      expect(houseArtists, isNot(contains('Megadeth')));
      expect(houseArtists, isNot(contains('Power Trip')));
      expect(houseBatch.any((t) => t.id == 'h_bad'), isFalse);
    });

    test('prefetchInitial + nextOrInitialBatch delivers initial batch once then walks graph on refill', () async {
      var anchorCalls = 0;
      debugTrackRadioHttp = MockClient((_) async => http.Response(jsonEncode({'data': []}), 200));
      debugTrackRadioRelated = (source, id) async {
        if (id == 'yt_seed') {
          anchorCalls++;
          return [
            _mk(id: 'yt_next1', title: 'Track One', artist: 'Artist One'),
            _mk(id: 'yt_next2', title: 'Track Two', artist: 'Artist Two'),
          ];
        }
        if (id == 'yt_next1') {
          return [
            _mk(id: 'yt_hop2', title: 'Deep Cut', artist: 'Artist Three'),
          ];
        }
        return const <Track>[];
      };
      debugTrackRadioSearch = (query, source) async => const <Track>[];

      final session = createTrackRadioSession(
        _mk(id: 'yt_seed', title: 'Seed Track', artist: 'Seed Artist'),
      )..prefetchInitial();

      final first = await session.nextOrInitialBatch();
      expect(anchorCalls, 1);
      expect(first.map((t) => t.id), containsAll(['yt_next1', 'yt_next2']));

      final second = await session.nextOrInitialBatch();
      expect(anchorCalls, 1);
      expect(second.map((t) => t.id), contains('yt_hop2'));
    });

    test('fast skip prunes artist for this session while like promotes track to priority pivot', () async {
      debugTrackRadioHttp = MockClient((_) async => http.Response(jsonEncode({'data': []}), 200));
      debugTrackRadioSearch = (query, source) async => const <Track>[];

      final usedPivots = <String>[];
      debugTrackRadioRelated = (source, id) async {
        usedPivots.add(id);
        if (id == 'yt_seed') {
          return [
            _mk(id: 'yt_skip_me', title: 'Skip Song', artist: 'Unwanted Artist'),
            _mk(id: 'yt_like_me', title: 'Awesome Song', artist: 'Loved Artist'),
          ];
        }
        if (id == 'yt_like_me') {
          return [
            _mk(id: 'yt_still_bad', title: 'Another Skip', artist: 'Unwanted Artist'),
            _mk(id: 'yt_great_next', title: 'Great Followup', artist: 'Fresh Artist'),
          ];
        }
        return const <Track>[];
      };

      final seed = _mk(id: 'yt_seed', title: 'Seed Song', artist: 'Seed Artist');
      final session = createTrackRadioSession(seed);
      final batch1 = await session.initialBatch();
      expect(batch1.length, 2);

      final skippedTrack = batch1.firstWhere((t) => t.id == 'yt_skip_me');
      final likedTrack = batch1.firstWhere((t) => t.id == 'yt_like_me');

      // Fast skip (< 18s) on Unwanted Artist + like on Loved Artist.
      session.recordOutcome(skippedTrack, 'skip', 4.0);
      session.recordOutcome(likedTrack, 'like', 0.0);

      expect(session.debugSkippedArtists, contains('unwantedartist'));
      expect(
        session.shouldPruneUpcomingOnSkip(
          _mk(id: 'any', title: 'Other Track', artist: 'Unwanted Artist'),
          skippedTrack,
        ),
        isTrue,
      );
      expect(session.debugPriorityYtPivots.first, 'yt_like_me');

      // Next refill must pivot on yt_like_me and exclude Unwanted Artist!
      final batch2 = await session.nextBatch();
      expect(usedPivots, contains('yt_like_me'));
      expect(batch2.any((t) => t.artist == 'Unwanted Artist'), isFalse);
      expect(batch2.any((t) => t.id == 'yt_great_next'), isTrue);
    });

    test('extractSeedArtistNames handles featurings in artist and title', () {
      final collab = _mk(
        id: 'c1',
        title: 'Instant Crush (feat. Julian Casablancas)',
        artist: 'Daft Punk',
      );
      final names = extractSeedArtistNames(
        collab,
        analyzeTrackQuery(collab.title, collab.artist),
      );
      expect(names, containsAll(['Daft Punk', 'Julian Casablancas']));
    });

    test('Track Radio settings control variant filtering, live adaptation, and discovery ratio', () {
      final studioSeed = _mk(id: 's_set', title: 'Midnight City', artist: 'M83');
      final studioQ = analyzeTrackQuery(studioSeed.title, studioSeed.artist);
      final remixCand = _mk(id: 'r_set', title: 'Kids (Club Remix)', artist: 'MGMT');

      // Variants allowed when filterVariants is disabled, while hard junk stays blocked.
      expect(
        isCleanRadioCandidate(
          seed: studioSeed,
          seedQ: studioQ,
          cand: remixCand,
          filterVariants: false,
        ),
        isTrue,
      );
      expect(
        isCleanRadioCandidate(
          seed: studioSeed,
          seedQ: studioQ,
          cand: _mk(id: 'k_set', title: 'Kids Karaoke', artist: 'Karaoke'),
          filterVariants: false,
        ),
        isFalse,
      );

      // Live adaptation can be disabled per-session.
      final sessionNoAdapt = TrackRadioSession(studioSeed, liveAdapt: false);
      final skipped = _mk(id: 'sk1', title: 'Other', artist: 'Other Artist');
      sessionNoAdapt.recordOutcome(skipped, 'skip', 3.0);
      expect(sessionNoAdapt.debugSkippedArtists, isEmpty);
      expect(sessionNoAdapt.shouldPruneUpcomingOnSkip(skipped, skipped), isFalse);

      // Discovery mode 2 (Hidden gems) prioritizes gems much more than mode 0 (Familiar).
      final yt = [for (var i = 0; i < 6; i++) _mk(id: 'y$i', title: 'YT $i', artist: 'YTArt $i')];
      final peers = [for (var i = 0; i < 6; i++) _mk(id: 'p$i', title: 'Peer $i', artist: 'PeerArt $i')];
      final gems = [for (var i = 0; i < 6; i++) _mk(id: 'g$i', title: 'Gem $i', artist: 'GemArt $i')];

      final familiarBatch = assembleRadioBatch(
        seed: studioSeed,
        ytTracks: yt,
        peerTracks: peers,
        gemTracks: gems,
        emittedIds: {'youtube:s_set'},
        emittedSongKeys: <String>{},
        artistEmittedTotal: <String, int>{},
        discoveryMode: 0,
        targetCount: 8,
      );
      final gemsBatch = assembleRadioBatch(
        seed: studioSeed,
        ytTracks: yt,
        peerTracks: peers,
        gemTracks: gems,
        emittedIds: {'youtube:s_set'},
        emittedSongKeys: <String>{},
        artistEmittedTotal: <String, int>{},
        discoveryMode: 2,
        targetCount: 8,
      );

      final familiarGemCount = familiarBatch.where((t) => t.id.startsWith('g')).length;
      final hiddenGemCount = gemsBatch.where((t) => t.id.startsWith('g')).length;
      expect(hiddenGemCount, greaterThan(familiarGemCount));
    });
  });
}
