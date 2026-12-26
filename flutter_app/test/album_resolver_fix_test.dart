import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:poly_music/album_page.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/client_album_resolver.dart';
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/web_core.dart';

class _StubRustCore extends WebRustCore {
  @override
  Future<Track> crateApiCoreTrackFromLink({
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
        durationSec: 185.0,
        url: source == 'youtube'
            ? 'https://www.youtube.com/watch?v=$id'
            : 'https://soundcloud.com/$id',
      );
}

Track _scTrack({
  required String id,
  required String title,
  required String artist,
  double durationSec = 185.0,
}) =>
    Track(
      source: 'soundcloud',
      id: id,
      title: title,
      artist: artist,
      artwork: 'https://i1.sndcdn.com/artworks-001-t500x500.jpg',
      durationSec: durationSec,
      url: 'https://soundcloud.com/$id',
    );

Map<String, dynamic> _ytmAlbumSearchRow({
  required String browseId,
  required String title,
  required String artist,
  String year = '2018',
}) =>
    {
      'musicResponsiveListItemRenderer': {
        'navigationEndpoint': {
          'browseEndpoint': {'browseId': browseId},
        },
        'flexColumns': [
          {
            'musicResponsiveListItemFlexColumnRenderer': {
              'text': {
                'runs': [
                  {'text': title},
                ],
              },
            },
          },
          {
            'musicResponsiveListItemFlexColumnRenderer': {
              'text': {
                'runs': [
                  {'text': 'Album'},
                  {'text': ' • '},
                  {'text': artist},
                  {'text': ' • '},
                  {'text': year},
                ],
              },
            },
          },
        ],
      },
    };

Map<String, dynamic> _ytmAlbumBrowsePayload({
  required String title,
  required String artist,
  required List<(String id, String title, String clock)> tracks,
  String year = '2018',
}) =>
    {
      'header': {
        'musicResponsiveHeaderRenderer': {
          'title': {
            'runs': [
              {'text': title},
            ],
          },
          'straplineTextOne': {
            'runs': [
              {'text': artist},
            ],
          },
          'thumbnail': {
            'musicThumbnailRenderer': {
              'thumbnail': {
                'thumbnails': [
                  {
                    'url':
                        'https://lh3.googleusercontent.com/arhiv_cover=w226-h226-l90-rj',
                  },
                ],
              },
            },
          },
          'subtitle': {
            'runs': [
              {'text': 'Album'},
              {'text': ' • '},
              {'text': year},
            ],
          },
        },
      },
      'contents': {
        'twoColumnBrowseResultsRenderer': {
          'secondaryContents': {
            'sectionListRenderer': {
              'contents': [
                {
                  'musicShelfRenderer': {
                    'contents': [
                      for (final t in tracks)
                        {
                          'musicResponsiveListItemRenderer': {
                            'playlistItemData': {'videoId': t.$1},
                            'flexColumns': [
                              {
                                'musicResponsiveListItemFlexColumnRenderer': {
                                  'text': {
                                    'runs': [
                                      {'text': t.$2},
                                    ],
                                  },
                                },
                              },
                            ],
                            'fixedColumns': [
                              {
                                'musicResponsiveListItemFixedColumnRenderer': {
                                  'text': {
                                    'runs': [
                                      {'text': t.$3},
                                    ],
                                  },
                                },
                              },
                            ],
                          },
                        },
                    ],
                  },
                },
              ],
            },
          },
        },
      },
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    RustLib.initMock(api: _StubRustCore());
  });

  setUp(() async {
    debugDisableClientAlbumDiskCache = true;
    debugClientAlbumHttp = null;
    debugClientAlbumSearch = null;
    debugClientAlbumTrackBuilder = null;
    debugCatalogAlbumSummaryResolver = null;
    debugCatalogAlbumServerFetcher = null;
    debugForceCatalogAlbumWeb = null;
    debugCatalogLocalTimeout = null;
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
    debugCatalogAlbumSummaryResolver = null;
    debugCatalogAlbumServerFetcher = null;
    debugForceCatalogAlbumWeb = null;
    debugCatalogLocalTimeout = null;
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

  group('_scorePlayableMatch SoundCloud "Artist - Title" matching', () {
    const dvoretsCatalog = ClientCatalogTrack(
      title: 'Дворец',
      artist: 'Рыцарь Диких Яблок',
      durationSec: 185.0,
    );

    const listyaCatalog = ClientCatalogTrack(
      title: 'Листья',
      artist: 'Рыцарь Диких Яблок',
      durationSec: 160.0,
    );

    test(
      'matches SoundCloud fan reupload "Рыцарь Диких Яблок - Дворец" by "etoroma"',
      () {
        final fanUpload = _scTrack(
          id: 'etoroma/dvorets',
          title: 'Рыцарь Диких Яблок - Дворец',
          artist: 'etoroma',
          durationSec: 185.0,
        );
        final score = scorePlayableMatch(dvoretsCatalog, fanUpload);
        expect(score, isNotNull);
        expect(score!, greaterThanOrEqualTo(2.4));
      },
    );

    test(
      'matches em-dash fan reupload even when uploader looks like a real name ("Anna Bonnie")',
      () {
        final fanUpload = _scTrack(
          id: 'anna-bonnie/listya',
          title: 'Рыцарь Диких Яблок — Листья',
          artist: 'Anna Bonnie',
          durationSec: 162.0,
        );
        final score = scorePlayableMatch(listyaCatalog, fanUpload);
        expect(score, isNotNull);
        expect(score!, greaterThanOrEqualTo(2.4));
      },
    );

    test(
      'rejects slowed + reverb, cover, and remix variants (both raw and embedded)',
      () {
        final rejectedCases = <Track>[
          _scTrack(
            id: 's1',
            title: 'Дворец (slowed + reverb)',
            artist: 'Рыцарь Диких Яблок',
            durationSec: 185.0,
          ),
          _scTrack(
            id: 's2',
            title: 'Рыцарь Диких Яблок - Дворец (slowed + reverb)',
            artist: 'etoroma',
            durationSec: 185.0,
          ),
          _scTrack(
            id: 'c1',
            title: 'Дворец (cover)',
            artist: 'Рыцарь Диких Яблок',
            durationSec: 185.0,
          ),
          _scTrack(
            id: 'c2',
            title: 'Рыцарь Диких Яблок - Дворец (cover)',
            artist: 'etoroma',
            durationSec: 185.0,
          ),
          _scTrack(
            id: 'c3',
            title: 'Рыцарь Диких Яблок - Дворец (кавер на гитаре)',
            artist: 'guitar_guy',
            durationSec: 185.0,
          ),
          _scTrack(
            id: 'r1',
            title: 'Рыцарь Диких Яблок - Дворец (remix)',
            artist: 'dj_edit',
            durationSec: 185.0,
          ),
        ];

        for (final cand in rejectedCases) {
          expect(
            scorePlayableMatch(dvoretsCatalog, cand),
            isNull,
            reason: 'should reject "${cand.title}" by "${cand.artist}"',
          );
        }
      },
    );

    test(
      'preserves duration preview guard and rejects mismatched embedded artist',
      () {
        final preview = _scTrack(
          id: 'p1',
          title: 'Рыцарь Диких Яблок - Дворец',
          artist: 'etoroma',
          durationSec: 30.0,
        );
        expect(scorePlayableMatch(dvoretsCatalog, preview), isNull);

        final wrongArtist = _scTrack(
          id: 'w1',
          title: 'Другой Исполнитель - Дворец',
          artist: 'etoroma',
          durationSec: 185.0,
        );
        expect(scorePlayableMatch(dvoretsCatalog, wrongArtist), isNull);
      },
    );

    test('still allows a remix candidate when catalog track is itself a remix', () {
      const remixCatalog = ClientCatalogTrack(
        title: 'Дворец (Remix)',
        artist: 'Рыцарь Диких Яблок',
        durationSec: 190.0,
      );
      final remixCand = _scTrack(
        id: 'rx1',
        title: 'Рыцарь Диких Яблок - Дворец (Remix)',
        artist: 'etoroma',
        durationSec: 190.0,
      );
      expect(scorePlayableMatch(remixCatalog, remixCand), isNotNull);
    });
  });

  group('Fast YTM MPREb_ path & iTunes RU coverage in resolveAlbumBySummary', () {
    test(
      'resolves deezer:70651162 ("Архив") via fast YTM MPREb_ browse with 0 per-track searches',
      () async {
        var localSearchCalls = 0;
        debugClientAlbumSearch = (query, source) async {
          localSearchCalls++;
          return const [];
        };

        debugClientAlbumHttp = MockClient((req) async {
          if (req.url.host == 'api.deezer.com' &&
              req.url.path == '/album/70651162') {
            return http.Response(
              jsonEncode({
                'id': 70651162,
                'title': 'Архив',
                'record_type': 'album',
                'release_date': '2018-08-10',
                'cover_xl':
                    'https://cdn-images.dzcdn.net/images/cover/arhiv/1000x1000.jpg',
                'artist': {'name': 'Рыцарь Диких Яблок'},
                'tracks': {
                  'data': [
                    {'title': 'Маяк', 'duration': 180, 'artist': {'name': 'Рыцарь Диких Яблок'}},
                    {'title': 'Залив', 'duration': 195, 'artist': {'name': 'Рыцарь Диких Яблок'}},
                    {'title': 'Кассета', 'duration': 170, 'artist': {'name': 'Рыцарь Диких Яблок'}},
                    {'title': 'Дом', 'duration': 200, 'artist': {'name': 'Рыцарь Диких Яблок'}},
                  ],
                },
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (req.url.host == 'music.youtube.com' &&
              req.url.path == '/sw.js_data') {
            return http.Response('"CgtTestVisitorId123456"', 200);
          }
          if (req.url.host == 'music.youtube.com' &&
              req.url.path.contains('/youtubei/v1/search')) {
            final body = jsonDecode(req.body) as Map<String, dynamic>;
            expect(body['params'], 'EgWKAQIYAWoKEAkQAxAEEAoQBQ%3D%3D');
            return http.Response(
              jsonEncode({
                'contents': {
                  'items': [
                    _ytmAlbumSearchRow(
                      browseId: 'MPREb_12E5TUovOHF',
                      title: 'Архив',
                      artist: 'Рыцарь Диких Яблок',
                    ),
                  ],
                },
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (req.url.host == 'music.youtube.com' &&
              req.url.path.contains('/youtubei/v1/browse')) {
            final body = jsonDecode(req.body) as Map<String, dynamic>;
            expect(body['browseId'], 'MPREb_12E5TUovOHF');
            return http.Response(
              jsonEncode(
                _ytmAlbumBrowsePayload(
                  title: 'Архив',
                  artist: 'Рыцарь Диких Яблок',
                  tracks: const [
                    ('Cq25UiCkoYQ', 'Маяк', '3:00'),
                    ('vidZaliv002', 'Залив', '3:15'),
                    ('vidKass0003', 'Кассета', '2:50'),
                    ('vidDom00004', 'Дом', '3:20'),
                  ],
                ),
              ),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response('{}', 404);
        });

        const summary = ArtistAlbumSummary(
          id: 'deezer:70651162',
          source: 'deezer',
          catalogId: '70651162',
          title: 'Архив',
          artist: 'Рыцарь Диких Яблок',
          year: 2018,
          kind: 'album',
        );

        final album = await resolveAlbumBySummary(summary);
        expect(album, isNotNull);
        expect(album!.id, 'MPREb_12E5TUovOHF');
        expect(album.source, 'youtube');
        expect(album.title, 'Архив');
        expect(album.tracks.length, 4);
        expect(album.tracks.first.id, 'Cq25UiCkoYQ');
        expect(localSearchCalls, 0);
      },
    );

    test(
      'rejects non-overlapping YTM MPREb_ album and falls back to SoundCloud "Artist - Title" assembly',
      () async {
        debugClientAlbumHttp = MockClient((req) async {
          if (req.url.host == 'api.deezer.com' &&
              req.url.path == '/album/70932362') {
            return http.Response(
              jsonEncode({
                'id': 70932362,
                'title': 'Дворец',
                'record_type': 'ep',
                'release_date': '2018-09-01',
                'artist': {'name': 'Рыцарь Диких Яблок'},
                'tracks': {
                  'data': [
                    {'title': 'Листья', 'duration': 160, 'artist': {'name': 'Рыцарь Диких Яблок'}},
                    {'title': 'Дворец', 'duration': 185, 'artist': {'name': 'Рыцарь Диких Яблок'}},
                  ],
                },
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (req.url.host == 'music.youtube.com' &&
              req.url.path == '/sw.js_data') {
            return http.Response('"CgtTestVisitorId123456"', 200);
          }
          if (req.url.host == 'music.youtube.com' &&
              req.url.path.contains('/youtubei/v1/search')) {
            return http.Response(
              jsonEncode({
                'contents': {
                  'items': [
                    _ytmAlbumSearchRow(
                      browseId: 'MPREb_WrongTracks99',
                      title: 'Дворец',
                      artist: 'Рыцарь Диких Яблок',
                    ),
                  ],
                },
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (req.url.host == 'music.youtube.com' &&
              req.url.path.contains('/youtubei/v1/browse')) {
            return http.Response(
              jsonEncode(
                _ytmAlbumBrowsePayload(
                  title: 'Дворец',
                  artist: 'Рыцарь Диких Яблок',
                  tracks: const [
                    ('wrongVid001', 'Совсем Другой Трек 1', '3:00'),
                    ('wrongVid002', 'Совсем Другой Трек 2', '3:10'),
                  ],
                ),
              ),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response('{}', 404);
        });

        debugClientAlbumSearch = (query, source) async {
          if (source != 'soundcloud') return const [];
          return [
            _scTrack(
              id: 'anna/listya',
              title: 'Рыцарь Диких Яблок - Листья',
              artist: 'Anna Bonnie',
              durationSec: 160.0,
            ),
            _scTrack(
              id: 'etoroma/dvorets',
              title: 'Рыцарь Диких Яблок - Дворец',
              artist: 'etoroma',
              durationSec: 185.0,
            ),
            _scTrack(
              id: 'etoroma/dvorets-slowed',
              title: 'Рыцарь Диких Яблок - Дворец (slowed + reverb)',
              artist: 'etoroma',
              durationSec: 185.0,
            ),
          ];
        };

        const summary = ArtistAlbumSummary(
          id: 'deezer:70932362',
          source: 'deezer',
          catalogId: '70932362',
          title: 'Дворец',
          artist: 'Рыцарь Диких Яблок',
          kind: 'ep',
        );

        final album = await resolveAlbumBySummary(summary);
        expect(album, isNotNull);
        expect(album!.source, 'soundcloud');
        expect(album.tracks.length, 2);
        expect(album.tracks[0].id, 'anna/listya');
        expect(album.tracks[1].id, 'etoroma/dvorets');
      },
    );

    test(
      'itunes catalog lookup tries country=RU first and falls back to country=US + YTM fast path',
      () async {
        final seenItunesCountries = <String>[];

        debugClientAlbumHttp = MockClient((req) async {
          if (req.url.host == 'itunes.apple.com' && req.url.path == '/lookup') {
            final c = req.url.queryParameters['country'] ?? '';
            seenItunesCountries.add(c);
            if (c == 'RU') {
              return http.Response(
                jsonEncode({'resultCount': 0, 'results': []}),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }
            return http.Response(
              jsonEncode({
                'results': [
                  {
                    'wrapperType': 'collection',
                    'collectionId': 1499378108,
                    'collectionName': 'OK Computer',
                    'artistName': 'Radiohead',
                    'releaseDate': '1997-05-21T07:00:00Z',
                  },
                  {
                    'wrapperType': 'track',
                    'kind': 'song',
                    'trackName': 'Airbag',
                    'artistName': 'Radiohead',
                    'discNumber': 1,
                    'trackNumber': 1,
                    'trackTimeMillis': 284000,
                  },
                  {
                    'wrapperType': 'track',
                    'kind': 'song',
                    'trackName': 'Paranoid Android',
                    'artistName': 'Radiohead',
                    'discNumber': 1,
                    'trackNumber': 2,
                    'trackTimeMillis': 383000,
                  },
                ],
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (req.url.host == 'music.youtube.com' &&
              req.url.path == '/sw.js_data') {
            return http.Response('"CgtTestVisitorId123456"', 200);
          }
          if (req.url.host == 'music.youtube.com' &&
              req.url.path.contains('/youtubei/v1/search')) {
            return http.Response(
              jsonEncode({
                'contents': {
                  'items': [
                    _ytmAlbumSearchRow(
                      browseId: 'MPREb_OkComp1997',
                      title: 'OK Computer',
                      artist: 'Radiohead',
                      year: '1997',
                    ),
                  ],
                },
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (req.url.host == 'music.youtube.com' &&
              req.url.path.contains('/youtubei/v1/browse')) {
            return http.Response(
              jsonEncode(
                _ytmAlbumBrowsePayload(
                  title: 'OK Computer',
                  artist: 'Radiohead',
                  year: '1997',
                  tracks: const [
                    ('ytAirbag001', 'Airbag', '4:44'),
                    ('ytParanoid2', 'Paranoid Android', '6:23'),
                  ],
                ),
              ),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response('{}', 404);
        });

        const summary = ArtistAlbumSummary(
          id: 'itunes:1499378108',
          source: 'itunes',
          catalogId: '1499378108',
          title: 'OK Computer',
          artist: 'Radiohead',
          year: 1997,
        );

        final album = await resolveAlbumBySummary(summary);
        expect(seenItunesCountries, ['RU', 'US']);
        expect(album, isNotNull);
        expect(album!.id, 'MPREb_OkComp1997');
        expect(album.tracks.length, 2);
      },
    );

    test(
      'resolves yandex:{id} catalog summary via Yandex album API + fast YTM MPREb_ path',
      () async {
        debugClientAlbumHttp = MockClient((req) async {
          if (req.url.host == 'api.music.yandex.net' &&
              req.url.path == '/albums/41194184/with-tracks') {
            return http.Response(
              jsonEncode({
                'result': {
                  'id': 41194184,
                  'title': 'Радио Пепел',
                  'year': 2024,
                  'type': 'album',
                  'coverUri': 'avatars.yandex.net/get-music-content/1/cover/%%',
                  'artists': [
                    {'name': 'Дайте танк (!)'},
                  ],
                  'volumes': [
                    [
                      {
                        'title': 'Маленький',
                        'durationMs': 185000,
                        'artists': [
                          {'name': 'Дайте танк (!)'},
                        ],
                      },
                      {
                        'title': 'Спам',
                        'durationMs': 170000,
                        'artists': [
                          {'name': 'Дайте танк (!)'},
                        ],
                      },
                    ],
                  ],
                },
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (req.url.host == 'music.youtube.com' &&
              req.url.path == '/sw.js_data') {
            return http.Response('"CgtTestVisitorId123456"', 200);
          }
          if (req.url.host == 'music.youtube.com' &&
              req.url.path.contains('/youtubei/v1/search')) {
            return http.Response(
              jsonEncode({
                'contents': {
                  'items': [
                    _ytmAlbumSearchRow(
                      browseId: 'MPREb_RadioPepel1',
                      title: 'Радио Пепел',
                      artist: 'Дайте танк (!)',
                      year: '2024',
                    ),
                  ],
                },
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          if (req.url.host == 'music.youtube.com' &&
              req.url.path.contains('/youtubei/v1/browse')) {
            return http.Response(
              jsonEncode(
                _ytmAlbumBrowsePayload(
                  title: 'Радио Пепел',
                  artist: 'Дайте танк (!)',
                  year: '2024',
                  tracks: const [
                    ('ytMalenk001', 'Маленький', '3:05'),
                    ('ytSpam00002', 'Спам', '2:50'),
                  ],
                ),
              ),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response('{}', 404);
        });

        const summary = ArtistAlbumSummary(
          id: 'yandex:41194184',
          source: 'yandex',
          catalogId: '41194184',
          title: 'Радио Пепел',
          artist: 'Дайте танк (!)',
        );

        final album = await resolveAlbumBySummary(summary);
        expect(album, isNotNull);
        expect(album!.id, 'MPREb_RadioPepel1');
        expect(album.tracks.length, 2);
      },
    );

    test(
      'fetchArtistAlbums iTunes fallback queries country=RU first then falls back to US',
      () async {
        final itunesSearchCountries = <String>[];
        debugClientAlbumHttp = MockClient((req) async {
          if (req.url.host == 'api.deezer.com') {
            return http.Response(jsonEncode({'data': []}), 200);
          }
          if (req.url.host == 'itunes.apple.com' && req.url.path == '/search') {
            final c = req.url.queryParameters['country'] ?? '';
            itunesSearchCountries.add(c);
            if (c == 'RU') {
              return http.Response(jsonEncode({'results': []}), 200);
            }
            return http.Response(
              jsonEncode({
                'results': [
                  {
                    'artistName': 'Radiohead',
                    'collectionId': 1097861387,
                    'collectionName': 'OK Computer',
                    'trackCount': 12,
                    'releaseDate': '1997-05-21T07:00:00Z',
                  },
                ],
              }),
              200,
              headers: {'content-type': 'application/json; charset=utf-8'},
            );
          }
          return http.Response('{}', 404);
        });

        final albums = await fetchArtistAlbums('Radiohead', forceRefresh: true);
        expect(itunesSearchCountries, ['RU', 'US']);
        expect(albums, hasLength(1));
        expect(albums.first.id, 'itunes:1097861387');
      },
    );
  });

  group('fetchCatalogAlbum server fallback (native & web)', () {
    const arhivSummary = ArtistAlbumSummary(
      id: 'deezer:70651162',
      source: 'deezer',
      catalogId: '70651162',
      title: 'Архив',
      artist: 'Рыцарь Диких Яблок',
      year: 2018,
      kind: 'album',
    );

    Map<String, dynamic> serverArhivResponse() => {
          'album': {
            'id': 'deezer:70651162',
            'source': 'youtube',
            'title': 'Архив',
            'artist': 'Рыцарь Диких Яблок',
            'year': 2018,
            'kind': 'album',
            'artwork':
                'https://cdn-images.dzcdn.net/images/cover/arhiv/1000x1000.jpg',
            'tracks': [
              {
                'source': 'youtube',
                'id': 'Cq25UiCkoYQ',
                'title': 'Маяк',
                'artist': 'Рыцарь Диких Яблок',
                'duration_sec': 180.0,
              },
              {
                'source': 'youtube',
                'id': 'vidZaliv002',
                'title': 'Залив',
                'artist': 'Рыцарь Диких Яблок',
                'duration_sec': 195.0,
              },
            ],
          },
        };

    test(
      'native: falls back to Poly Music GET /api/albums/{id} when local resolver returns null',
      () async {
        var localCalls = 0;
        final requestedPaths = <String>[];

        debugCatalogAlbumSummaryResolver = (summary, {forceRefresh = false}) async {
          localCalls++;
          return null;
        };

        Api.setHttpClientForTest(
          MockClient((req) async {
            requestedPaths.add(req.url.path);
            if (req.url.path == '/api/albums/deezer%3A70651162' ||
                req.url.path == '/api/albums/deezer:70651162') {
              return http.Response(
                jsonEncode(serverArhivResponse()),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }
            return http.Response('{"error":"not_found"}', 404);
          }),
        );

        final album = await fetchCatalogAlbum(arhivSummary);
        expect(localCalls, 1);
        expect(requestedPaths, hasLength(1));
        expect(requestedPaths.first, contains('/api/albums/'));
        expect(album, isNotNull);
        expect(album!.title, 'Архив');
        expect(album.tracks.length, 2);
        expect(album.tracks.first.id, 'Cq25UiCkoYQ');
      },
    );

    test(
      'native: falls back to server when local resolver returns empty tracks or times out',
      () async {
        // Case 1: local returns empty tracklist
        debugCatalogAlbumSummaryResolver = (summary, {forceRefresh = false}) async =>
            const AlbumData(
              id: 'deezer:70651162',
              source: 'deezer',
              title: 'Архив',
              artist: 'Рыцарь Диких Яблок',
              tracks: [],
            );

        Api.setHttpClientForTest(
          MockClient((req) async {
            if (req.url.path.startsWith('/api/albums/')) {
              return http.Response(
                jsonEncode(serverArhivResponse()),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }
            return http.Response('{"error":"not_found"}', 404);
          }),
        );

        final fromEmpty = await fetchCatalogAlbum(arhivSummary);
        expect(fromEmpty, isNotNull);
        expect(fromEmpty!.tracks.length, 2);

        // Case 2: local times out
        clearTrackAlbumCache();
        debugCatalogLocalTimeout = const Duration(milliseconds: 30);
        debugCatalogAlbumSummaryResolver = (summary, {forceRefresh = false}) async {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          return null;
        };

        final fromTimeout = await fetchCatalogAlbum(arhivSummary);
        expect(fromTimeout, isNotNull);
        expect(fromTimeout!.tracks.length, 2);
      },
    );

    test(
      'native: falls back to /api/music/album with catalog params (never song title) when /api/albums/{id} 404s',
      () async {
        await Api.instance.debugSaveSession('test_tok', {'id': 7, 'username': 'gordey'});

        debugCatalogAlbumSummaryResolver = (summary, {forceRefresh = false}) async =>
            null;

        Uri? fallbackUri;
        Api.setHttpClientForTest(
          MockClient((req) async {
            if (req.url.path.startsWith('/api/albums/')) {
              return http.Response('{"error":"not_found"}', 404);
            }
            if (req.url.path == '/api/music/album') {
              fallbackUri = req.url;
              return http.Response(
                jsonEncode(serverArhivResponse()),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }
            return http.Response('{}', 404);
          }),
        );

        final album = await fetchCatalogAlbum(arhivSummary);
        expect(album, isNotNull);
        expect(album!.tracks.length, 2);
        expect(fallbackUri, isNotNull);
        expect(fallbackUri!.queryParameters['album_id'], 'deezer:70651162');
        expect(fallbackUri!.queryParameters['catalog_source'], 'deezer');
        expect(fallbackUri!.queryParameters['catalog_id'], '70651162');
        expect(fallbackUri!.queryParameters['album_title'], 'Архив');
        expect(fallbackUri!.queryParameters['artist'], 'Рыцарь Диких Яблок');
        expect(fallbackUri!.queryParameters.containsKey('title'), isFalse);
      },
    );

    test(
      'web: bypasses local resolver completely and fetches directly from Poly Music server',
      () async {
        debugForceCatalogAlbumWeb = true;
        var localCalls = 0;
        final requestedPaths = <String>[];

        debugCatalogAlbumSummaryResolver = (summary, {forceRefresh = false}) async {
          localCalls++;
          return null;
        };

        Api.setHttpClientForTest(
          MockClient((req) async {
            requestedPaths.add(req.url.path);
            if (req.url.path.startsWith('/api/albums/')) {
              return http.Response(
                jsonEncode(serverArhivResponse()),
                200,
                headers: {'content-type': 'application/json; charset=utf-8'},
              );
            }
            return http.Response('{"error":"not_found"}', 404);
          }),
        );

        final album = await fetchCatalogAlbum(arhivSummary);
        expect(localCalls, 0);
        expect(requestedPaths, hasLength(1));
        expect(requestedPaths.first, contains('/api/albums/'));
        expect(album, isNotNull);
        expect(album!.title, 'Архив');
        expect(album.tracks.length, 2);
      },
    );

    test(
      'web: transient server error does not poison cache so immediate retry succeeds',
      () async {
        debugForceCatalogAlbumWeb = true;
        var attempts = 0;

        debugCatalogAlbumServerFetcher = (
          summary, {
          required forceRefresh,
          required timeout,
        }) async {
          attempts++;
          if (attempts == 1) {
            throw ApiException('http_503');
          }
          return AlbumData(
            id: summary.id,
            source: 'youtube',
            title: summary.title,
            artist: summary.artist,
            tracks: [
              _scTrack(
                id: 'etoroma/mayak',
                title: 'Маяк',
                artist: 'Рыцарь Диких Яблок',
              ),
            ],
          );
        };

        final first = await fetchCatalogAlbum(arhivSummary);
        expect(first, isNull);
        expect(attempts, 1);

        final second = await fetchCatalogAlbum(arhivSummary);
        expect(second, isNotNull);
        expect(second!.tracks.length, 1);
        expect(attempts, 2);
      },
    );
  });
}
