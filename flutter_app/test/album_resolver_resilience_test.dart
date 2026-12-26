import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:poly_music/album_page.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/client_album_resolver.dart';
import 'package:poly_music/smart_wave.dart' show trackFromServerJson;
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/src/rust/frb_generated.dart' show RustLib;
import 'package:poly_music/web_core.dart' show WebRustCore;

Track _scTrack(String id, String title, String artist, double dur) => Track(
      source: 'soundcloud',
      id: id,
      title: title,
      artist: artist,
      artwork: 'https://i1.sndcdn.com/artworks-001-t500x500.jpg',
      durationSec: dur,
      url: 'https://soundcloud.com/$id',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    RustLib.initMock(api: WebRustCore());
  });

  setUp(() async {
    debugDisableClientAlbumDiskCache = true;
    debugClientAlbumHttp = null;
    debugClientAlbumSearch = null;
    debugClientAlbumTrackBuilder = null;
    debugCustomAlbumResolver = null;
    debugArtistAlbumsFetcher = null;
    debugCatalogAlbumSummaryResolver = null;
    debugAlbumFetcher = null;
    debugAlbumNowMs = null;
    Api.instance.debugSecureRead = (_) async => null;
    Api.instance.debugSecureWrite = (_, _) async {};
    Api.instance.debugSecureDelete = (_) async {};
    await Api.instance.clearSession();
    clearClientAlbumResolverState();
    clearTrackAlbumCache();
  });

  tearDown(() async {
    debugClientAlbumHttp = null;
    debugClientAlbumSearch = null;
    debugClientAlbumTrackBuilder = null;
    debugCustomAlbumResolver = null;
    debugArtistAlbumsFetcher = null;
    debugCatalogAlbumSummaryResolver = null;
    debugAlbumFetcher = null;
    debugAlbumNowMs = null;
    Api.resetHttpClient();
    await Api.instance.clearSession();
    Api.instance.debugSecureRead = null;
    Api.instance.debugSecureWrite = null;
    Api.instance.debugSecureDelete = null;
    clearClientAlbumResolverState();
    clearTrackAlbumCache();
  });

  group('Album Resolver Resilience', () {
    test(
      'assembleCustomAlbumPayload with 1 unpinned track out of 5 preserves ALL 4 pinned tracks verbatim + keeps track 5',
      () async {
        debugClientAlbumTrackBuilder = ({
          required String source,
          required String id,
          required String title,
          required String artist,
          String? artwork,
        }) async =>
            Track(
              source: source,
              id: id,
              title: title,
              artist: artist,
              artwork: artwork,
              durationSec: 180.0,
              url: 'http://127.0.0.1:45123/t/0123456789abcdef0123456789abcdef/$source/$id',
            );

        // Local search ONLY matches track #5 (none of the 4 pinned tracks appear in search).
        debugClientAlbumSearch = (query, source) async {
          if (source == 'soundcloud' && query.toLowerCase().contains('track 5')) {
            return [
              _scTrack('sc_found_5', 'Track 5', 'FACE', 190.0),
            ];
          }
          return const [];
        };

        final payload = <String, dynamic>{
          'id': 'custom_face_5',
          'source': 'custom',
          'title': 'HATE LOVE',
          'artist': 'FACE',
          'year': 2017,
          'kind': 'album',
          'tracks': [
            {'title': 'Track 1', 'artist': 'FACE', 'duration_sec': 160.0, 'source': 'soundcloud', 'id': 'pinned_1'},
            {'title': 'Track 2', 'artist': 'FACE', 'duration_sec': 165.0, 'source': 'soundcloud', 'id': 'pinned_2'},
            {'title': 'Track 3', 'artist': 'FACE', 'duration_sec': 170.0, 'source': 'soundcloud', 'id': 'pinned_3'},
            {'title': 'Track 4', 'artist': 'FACE', 'duration_sec': 175.0, 'source': 'soundcloud', 'id': 'pinned_4'},
            // Unpinned track #5:
            {'title': 'Track 5', 'artist': 'FACE', 'duration_sec': 190.0},
          ],
        };

        final album = await assembleCustomAlbumPayload(payload);
        expect(album, isNotNull);
        expect(
          album!.tracks.length,
          5,
          reason: 'Custom album dropped tracks! Got ${album.tracks.length}/5',
        );
        expect(album.tracks[0].id, 'pinned_1');
        expect(album.tracks[1].id, 'pinned_2');
        expect(album.tracks[2].id, 'pinned_3');
        expect(album.tracks[3].id, 'pinned_4');
        expect(album.tracks[4].title, 'Track 5');
      },
    );

    test(
      'Degraded Current Joys — Voyager (16 catalog tracks, only 2 SC matches when YT unavailable) returns ALL 16/16 tracks',
      () async {
        const voyagerTitles = <String>[
          'Dancer in the Dark',
          'American Honey',
          'Naked',
          'Altered States',
          'Breaking the Waves',
          'Big Star',
          'Amateur',
          'Rebecca',
          'Shivers',
          'Something Real',
          'Money Making Machine',
          'Vagabond',
          'Calypso',
          'Voyager',
          'The Spirit or the Curse',
          'Phenomena',
        ];

        final cat = ClientCatalogAlbum(
          catalogSource: 'deezer',
          catalogId: '209037352',
          title: 'Voyager',
          artist: 'Current Joys',
          artwork: 'https://cdn-images.dzcdn.net/images/cover/voyager/1000x1000.jpg',
          year: 2021,
          kind: 'album',
          tracks: [
            for (var i = 0; i < voyagerTitles.length; i++)
              ClientCatalogTrack(
                title: voyagerTitles[i],
                artist: 'Current Joys',
                durationSec: 210.0 + i * 5,
              ),
          ],
        );

        // Simulate degraded RU / YT-unavailable + SC DRM on 14/16 tracks:
        // ONLY 'American Honey' & 'Amateur' exist unencrypted on SoundCloud.
        debugClientAlbumSearch = (query, source) async {
          if (source == 'youtube') return const [];
          final q = query.toLowerCase();
          if (q.contains('american honey')) {
            return [
              _scTrack(
                'secretlycanadian/american-honey',
                'Current Joys - American Honey',
                'Secretly Canadian',
                215.0,
              ),
            ];
          }
          if (q.contains('amateur')) {
            return [
              _scTrack(
                'secretlycanadian/amateur',
                'Current Joys - Amateur',
                'Secretly Canadian',
                240.0,
              ),
            ];
          }
          return const [];
        };

        final seed = Track(
          source: '',
          id: '',
          title: 'Voyager',
          artist: 'Current Joys',
          artwork: cat.artwork,
          durationSec: 0,
          url: '',
        );

        final album = await assembleCatalogAlbumLocally(cat, seed);
        expect(album, isNotNull);
        expect(
          album!.tracks.length,
          16,
          reason:
              'Degraded Voyager MUST keep 16/16 tracks (Catalog-First), got ${album.tracks.length}/16!',
        );
        // Exact order preserved:
        expect(album.tracks.map((t) => t.title).toList(), voyagerTitles);
        // Matched 2 tracks use native SoundCloud IDs:
        expect(album.tracks[1].source, 'soundcloud');
        expect(album.tracks[6].source, 'soundcloud');
        // All 14 unmatched tracks stay playable with source == 'catalog' & deterministic valid IDs:
        final catalogIdRe = RegExp(r'^[a-z]{2}:[A-Za-z0-9_:-]{1,96}$');
        for (var i = 0; i < 16; i++) {
          if (i == 1 || i == 6) continue;
          expect(album.tracks[i].source, 'catalog');
          expect(catalogIdRe.hasMatch(album.tracks[i].id), isTrue);
          expect(album.tracks[i].artist, 'Current Joys');
          expect(album.tracks[i].durationSec, greaterThan(0));
        }
      },
    );

    test(
      'Deezer and iTunes discography sort BEFORE dedup so 1-track single never hides full LP, canonical LP beats Drumless, and Deezer uses limit=100',
      () async {
        String? deezerLimitParam;
        debugClientAlbumHttp = MockClient((req) async {
          if (req.url.host == 'api.deezer.com' && req.url.path == '/search/artist') {
            return http.Response(
              jsonEncode({
                'data': [
                  {'id': 27, 'name': 'Daft Punk', 'nb_fan': 4000000},
                ],
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (req.url.host == 'api.deezer.com' &&
              req.url.path == '/artist/27/albums') {
            deezerLimitParam = req.url.queryParameters['limit'];
            return http.Response(
              jsonEncode({
                'data': [
                  // 1-track single listed FIRST with exact same title as LP!
                  {
                    'id': 90001,
                    'title': 'Discovery',
                    'record_type': 'single',
                    'release_date': '2001-01-01',
                    'cover_xl': 'https://cdn-images.dzcdn.net/images/cover/single/1000x1000.jpg',
                  },
                  // Full LP listed SECOND!
                  {
                    'id': 90002,
                    'title': 'Discovery',
                    'record_type': 'album',
                    'release_date': '2001-03-12',
                    'cover_xl': 'https://cdn-images.dzcdn.net/images/cover/lp/1000x1000.jpg',
                  },
                  // Drumless edition listed BEFORE canonical LP!
                  {
                    'id': 90003,
                    'title': 'Random Access Memories (Drumless Edition)',
                    'record_type': 'album',
                    'release_date': '2023-11-17',
                  },
                  {
                    'id': 90004,
                    'title': 'Random Access Memories',
                    'record_type': 'album',
                    'release_date': '2013-05-17',
                  },
                ],
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response('{}', 404);
        });

        final dzAlbums = await fetchArtistAlbums('Daft Punk', forceRefresh: true);
        expect(deezerLimitParam, '100', reason: 'Deezer must request limit=100');

        final discovery = dzAlbums.where((a) => a.title == 'Discovery').toList();
        expect(discovery, hasLength(1));
        expect(
          discovery.single.id,
          'deezer:90002',
          reason:
              '1-track single deezer:90001 hid full LP deezer:90002 due to dedup-before-sort!',
        );
        expect(discovery.single.kind, 'album');

        final ramIdx = dzAlbums.indexWhere((a) => a.id == 'deezer:90004');
        final drumlessIdx = dzAlbums.indexWhere((a) => a.id == 'deezer:90003');
        expect(ramIdx, greaterThanOrEqualTo(0));
        if (drumlessIdx >= 0) {
          expect(
            ramIdx,
            lessThan(drumlessIdx),
            reason: 'Canonical studio LP must rank above Drumless Edition!',
          );
        }

        // Now verify iTunes fallback also sorts BEFORE dedup!
        clearClientAlbumResolverState();
        debugClientAlbumHttp = MockClient((req) async {
          if (req.url.host == 'api.deezer.com') {
            return http.Response(jsonEncode({'data': []}), 200);
          }
          if (req.url.host == 'itunes.apple.com' && req.url.path == '/search') {
            return http.Response(
              jsonEncode({
                'results': [
                  // 1-track single appears FIRST!
                  {
                    'artistName': 'Frank Ocean',
                    'collectionId': 111111,
                    'collectionName': 'Blonde',
                    'trackCount': 1,
                    'releaseDate': '2016-08-20T07:00:00Z',
                  },
                  // 17-track studio LP appears SECOND!
                  {
                    'artistName': 'Frank Ocean',
                    'collectionId': 222222,
                    'collectionName': 'Blonde',
                    'trackCount': 17,
                    'releaseDate': '2016-08-20T07:00:00Z',
                  },
                ],
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response('{}', 404);
        });

        final itAlbums =
            await fetchArtistAlbums('Frank Ocean', forceRefresh: true);
        expect(itAlbums, hasLength(1));
        expect(
          itAlbums.single.id,
          'itunes:222222',
          reason:
              'iTunes 1-track single hid 17-track LP due to dedup-before-sort!',
        );
        expect(itAlbums.single.trackCount, 17);
      },
    );

    test(
      'trackFromServerJson accepts valid source: "catalog" tracks and rejects malformed catalog IDs',
      () async {
        final valid = await trackFromServerJson({
          'source': 'catalog',
          'id': 'dz:123456789',
          'title': 'Voyager',
          'artist': 'Current Joys',
          'artwork': 'https://cdn-images.dzcdn.net/images/cover/voyager/1000x1000.jpg',
          'duration_sec': 210.0,
        });

        expect(
          valid,
          isNotNull,
          reason: 'trackFromServerJson dropped valid source="catalog" track!',
        );
        expect(valid!.source, 'catalog');
        expect(valid.id, 'dz:123456789');
        expect(valid.title, 'Voyager');
        expect(valid.artist, 'Current Joys');
        expect(valid.durationSec, 210.0);

        // Malformed / injection catalog ID must still be rejected.
        final bad = await trackFromServerJson({
          'source': 'catalog',
          'id': '../evil/path',
          'title': 'Bad',
          'artist': 'Bad',
        });
        expect(bad, isNull);
      },
    );

    test(
      'transient offline / iTunes 403 error is rethrown by local resolver so fetchTrackAlbum retries and does NOT negative-cache',
      () async {
        var calls = 0;
        debugClientAlbumHttp = MockClient((req) async {
          if (req.url.host == 'itunes.apple.com' && req.url.path == '/search') {
            calls++;
            if (calls <= 2) {
              // Attempt 1 (and inner retry) hits iTunes HTTP 403 rate-limit!
              return http.Response('Forbidden', 403);
            }
            return http.Response(
              jsonEncode({
                'results': [
                  {
                    'trackName': 'Airbag',
                    'artistName': 'Radiohead',
                    'collectionName': 'OK Computer',
                    'collectionId': 1499378108,
                    'trackCount': 2,
                    'trackTimeMillis': 284000,
                  },
                ],
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (req.url.host == 'itunes.apple.com' && req.url.path == '/lookup') {
            return http.Response(
              jsonEncode({
                'results': [
                  {
                    'wrapperType': 'collection',
                    'collectionId': 1499378108,
                    'collectionName': 'OK Computer',
                    'artistName': 'Radiohead',
                  },
                  {
                    'wrapperType': 'track',
                    'kind': 'song',
                    'trackName': 'Airbag',
                    'artistName': 'Radiohead',
                    'trackNumber': 1,
                    'trackTimeMillis': 284000,
                  },
                  {
                    'wrapperType': 'track',
                    'kind': 'song',
                    'trackName': 'Paranoid Android',
                    'artistName': 'Radiohead',
                    'trackNumber': 2,
                    'trackTimeMillis': 383000,
                  },
                ],
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          // Deezer & YTM transiently offline on attempt 1:
          throw const SocketException('network down');
        });

        debugClientAlbumSearch = (q, src) async => const [];

        const seed = Track(
          source: 'soundcloud',
          id: 'sc_airbag',
          title: 'Airbag',
          artist: 'Radiohead',
          durationSec: 284.0,
          url: 'https://soundcloud.com/radiohead/airbag',
        );

        final alb = await fetchTrackAlbum(seed);
        expect(
          alb,
          isNotNull,
          reason:
              'Transient iTunes 403 + SocketException was swallowed & negative-cached instead of retrying!',
        );
        expect(alb!.title, 'OK Computer');
        expect(alb.tracks.length, 2);
      },
    );

    test(
      'Review #1223-4a: assembleCustomAlbumPayload keeps exact slot alignment when earlier entries have empty/malformed titles',
      () async {
        debugClientAlbumSearch = (query, source) async => const [];

        final payload = <String, dynamic>{
          'id': 'custom:aligned-1',
          'title': 'Aligned Album',
          'artist': 'Aligned Artist',
          'year': 2025,
          'kind': 'album',
          'tracks': [
            // Malformed & empty-title entries BEFORE real tracks must not shift pinned indices!
            'not-a-map',
            {'title': '   ', 'artist': 'Aligned Artist'},
            {
              'title': 'Pinned First',
              'artist': 'Aligned Artist',
              'source': 'youtube',
              'id': 'ytPinA11111',
              'duration_sec': 190,
            },
            {
              'title': 'Unpinned Middle',
              'artist': 'Aligned Artist',
              'duration_sec': 205,
            },
            {
              'title': 'Pinned Last',
              'artist': 'Aligned Artist',
              'source': 'soundcloud',
              'id': 'https://soundcloud.com/aligned/pinned-last',
              'duration_sec': 215,
            },
          ],
        };

        final album = await assembleCustomAlbumPayload(payload);
        expect(album, isNotNull);
        expect(album!.tracks.length, 3);
        expect(album.tracks[0].source, 'youtube');
        expect(album.tracks[0].id, 'ytPinA11111');
        expect(album.tracks[1].source, 'catalog');
        expect(album.tracks[1].title, 'Unpinned Middle');
        expect(album.tracks[2].source, 'soundcloud');
        expect(album.tracks[2].id, 'https://soundcloud.com/aligned/pinned-last');
      },
    );

    test(
      'Review #1223-4b: Deezer >25-track album fetches /album/{id}/tracks?limit=200 and returns all 32 tracks',
      () async {
        var fetchedTracksEndpoint = false;
        debugClientAlbumHttp = MockClient((req) async {
          if (req.url.host == 'api.deezer.com' &&
              req.url.path == '/album/272700102') {
            return http.Response(
              jsonEncode({
                'id': 272700102,
                'title': 'Donda (Deluxe)',
                'nb_tracks': 32,
                'record_type': 'album',
                'release_date': '2021-11-14',
                'artist': {'name': 'Kanye West'},
                'tracks': {
                  // Inline tracks truncated at 25 by Deezer API!
                  'data': [
                    for (var i = 1; i <= 25; i++)
                      {
                        'id': 900000 + i,
                        'title': 'Donda Track $i',
                        'duration': 200 + i,
                        'artist': {'name': 'Kanye West'},
                      },
                  ],
                },
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (req.url.host == 'api.deezer.com' &&
              req.url.path == '/album/272700102/tracks') {
            fetchedTracksEndpoint = true;
            expect(req.url.queryParameters['limit'], '200');
            return http.Response(
              jsonEncode({
                'data': [
                  for (var i = 1; i <= 32; i++)
                    {
                      'id': 900000 + i,
                      'title': 'Donda Track $i',
                      'duration': 200 + i,
                      'artist': {'name': 'Kanye West'},
                    },
                ],
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response('{}', 404);
        });
        debugClientAlbumSearch = (query, source) async => const [];

        final album = await resolveAlbumBySummary(
          const ArtistAlbumSummary(
            id: 'deezer:272700102',
            source: 'deezer',
            catalogId: '272700102',
            title: 'Donda (Deluxe)',
            artist: 'Kanye West',
            year: 2021,
            kind: 'album',
            trackCount: 32,
          ),
        );

        expect(fetchedTracksEndpoint, isTrue);
        expect(album, isNotNull);
        expect(album!.tracks.length, 32);
        expect(album.tracks.first.title, 'Donda Track 1');
        expect(album.tracks.last.title, 'Donda Track 32');
      },
    );
  });
}
