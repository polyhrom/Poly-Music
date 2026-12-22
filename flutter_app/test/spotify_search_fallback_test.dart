import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' show MockClient;
import 'package:poly_music/api.dart';
import 'package:poly_music/desktop/desktop_search_and_detail_views.dart'
    show DesktopSearchView;
import 'package:poly_music/desktop/desktop_theme_tokens.dart'
    show DesktopNavController, DesktopNavScope;
import 'package:poly_music/i18n.dart' show appLang;
import 'package:poly_music/main.dart' show friendlyError;
import 'package:poly_music/search_source_preset.dart';
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/web_core.dart';

class _MockSearchRustCore extends WebRustCore {
  final Map<String, String> settings = {};

  @override
  Future<String?> crateApiLibraryGetSetting({required String key}) async =>
      settings[key];

  @override
  Future<void> crateApiLibrarySetSetting({
    required String key,
    required String value,
  }) async {
    settings[key] = value;
  }

  @override
  Future<List<Track>> crateApiCoreSearchIn({
    required String query,
    required String source,
  }) async {
    throw Exception('network error: Spotify: слишком много запросов (429)');
  }

  @override
  Future<List<String>> crateApiLibrarySearchHistory() async => const [];

  @override
  Future<void> crateApiLibraryRememberSearch({required String query}) async {}
}

Track _track(
  String source,
  String id,
  String title, {
  String artist = 'Artist',
  String? artwork,
  double durationSec = 180.0,
}) =>
    Track(
      source: source,
      id: id,
      title: title,
      artist: artist,
      artwork: artwork,
      durationSec: durationSec,
      url: 'http://127.0.0.1:45678/t/tok/$source/$id',
    );

void main() {
  late _MockSearchRustCore mockCore;

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    mockCore = _MockSearchRustCore();
    RustLib.initMock(api: mockCore);
  });

  setUp(() async {
    appLang.value = 'ru';
    mockCore.settings.clear();
    resetSearchSourcePresetForTest();
    Api.instance.debugSecureRead = (_) async => null;
    Api.instance.debugSecureWrite = (_, _) async {};
    Api.instance.debugSecureDelete = (_) async {};
    Api.instance.debugFallbackDirProvider = () async => Directory.systemTemp;
    await Api.instance.clearSession();
    Api.resetHttpClient();
  });

  tearDown(() async {
    resetSearchSourcePresetForTest();
    await Api.instance.clearSession();
    Api.resetHttpClient();
  });

  group('resolveQuickSearchSources anti-spam guard', () {
    test('never includes spotify when includeSpotify is false', () {
      expect(
        resolveQuickSearchSources('spotify', includeSpotify: false),
        isEmpty,
      );
      expect(
        resolveQuickSearchSources('all', includeSpotify: false),
        ['soundcloud', 'youtube'],
      );
      expect(
        resolveQuickSearchSources('soundcloud', includeSpotify: false),
        ['soundcloud'],
      );
      expect(
        resolveQuickSearchSources('youtube', includeSpotify: false),
        ['youtube'],
      );
      expect(
        resolveQuickSearchSources('bandcamp', includeSpotify: false),
        ['bandcamp'],
      );

      customSearchPreset.value = const CustomSearchPreset(
        name: 'Mix',
        sources: ['soundcloud', 'bandcamp', 'spotify'],
      );
      expect(
        resolveQuickSearchSources('custom', includeSpotify: false),
        ['soundcloud', 'bandcamp'],
      );

      customSearchPreset.value = const CustomSearchPreset(
        name: 'Only Spotify',
        sources: ['spotify'],
      );
      expect(
        resolveQuickSearchSources('custom', includeSpotify: false),
        isEmpty,
      );
    });

    test('includes spotify only when includeSpotify is explicitly true', () {
      expect(
        resolveQuickSearchSources('spotify', includeSpotify: true),
        ['spotify'],
      );
      expect(
        resolveQuickSearchSources('all', includeSpotify: true),
        ['soundcloud', 'youtube', 'spotify'],
      );
      customSearchPreset.value = const CustomSearchPreset(
        name: 'Mix',
        sources: ['bandcamp', 'spotify'],
      );
      expect(
        resolveQuickSearchSources('custom', includeSpotify: true),
        ['bandcamp', 'spotify'],
      );
    });
  });

  group('hydrateServerTracks', () {
    test('hydrates raw server maps via trackFromLink and preserves durationSec', () async {
      final hydratedCalls = <(String, String, String, String, String?)>[];
      debugTrackFromLinkOverride = ({
        required String source,
        required String id,
        required String title,
        required String artist,
        String? artwork,
      }) async {
        hydratedCalls.add((source, id, title, artist, artwork));
        if (id == 'bad_id') {
          throw Exception('bad track link');
        }
        return Track(
          source: source,
          id: id,
          title: title,
          artist: artist,
          artwork: artwork,
          durationSec: 0.0, // Rust track_from_link leaves durationSec as 0.0
          url: 'http://127.0.0.1:9999/t/secret/$source/$id',
        );
      };

      final tracks = await hydrateServerTracks([
        {
          'source': 'spotify',
          'id': '4jvjzW7Hm0yK4LvvE0Paz9',
          'title': 'Falling Down',
          'artist': 'Lil Peep',
          'artwork': 'https://image-cdn-ak.spotifycdn.com/image/ab67616d',
          'duration_sec': 196.4,
        },
        // Duplicate should be dropped.
        {
          'source': 'spotify',
          'id': '4jvjzW7Hm0yK4LvvE0Paz9',
          'title': 'Falling Down (dup)',
          'artist': 'Lil Peep',
          'duration_sec': 196.4,
        },
        // Invalid id should be skipped cleanly without aborting batch.
        {
          'source': 'spotify',
          'id': 'bad_id',
          'title': 'Broken',
          'artist': 'Nobody',
          'duration_sec': 120,
        },
        // Missing title should be skipped.
        {
          'source': 'spotify',
          'id': '0KZi2EIPlUGzm75Mcp9MGo',
          'title': '',
          'artist': 'Empty',
        },
      ]);

      expect(tracks.length, 1);
      expect(tracks.first.source, 'spotify');
      expect(tracks.first.id, '4jvjzW7Hm0yK4LvvE0Paz9');
      expect(tracks.first.title, 'Falling Down');
      expect(tracks.first.artist, 'Lil Peep');
      expect(
        tracks.first.artwork,
        'https://image-cdn-ak.spotifycdn.com/image/ab67616d',
      );
      expect(tracks.first.durationSec, closeTo(196.4, 0.01));
      expect(
        tracks.first.url,
        'http://127.0.0.1:9999/t/secret/spotify/4jvjzW7Hm0yK4LvvE0Paz9',
      );
      expect(hydratedCalls.length, 2);
    });
  });

  group('searchWithSelectedSource transparent server fallback', () {
    setUp(() {
      debugTrackFromLinkOverride = ({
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
            durationSec: 0.0,
            url: 'http://127.0.0.1:40000/t/tok/$source/$id',
          );
    });

    test('local Spotify 429 seamlessly falls back to server tracks with preserved durationSec', () async {
      final serverCalls = <(String, String)>[];
      debugIsSignedInOverride = () => true;
      debugLocalSearchInOverride = ({required query, required source}) async {
        throw Exception('network error: Spotify: слишком много запросов (429)');
      };
      debugServerSearchOverride = ({required query, required source}) async {
        serverCalls.add((query, source));
        return [
          {
            'source': 'spotify',
            'id': '4jvjzW7Hm0yK4LvvE0Paz9',
            'title': 'Star Shopping',
            'artist': 'Lil Peep',
            'artwork': 'https://image-cdn-ak.spotifycdn.com/image/star',
            'duration_sec': 142.5,
          },
        ];
      };

      final res = await searchWithSelectedSource(
        query: 'lil peep',
        source: 'spotify',
      );
      expect(serverCalls, [('lil peep', 'spotify')]);
      expect(res.length, 1);
      expect(res.first.title, 'Star Shopping');
      expect(res.first.durationSec, closeTo(142.5, 0.01));
      expect(res.first.url, startsWith('http://127.0.0.1:40000/t/tok/spotify/'));
    });

    test('local Spotify empty result triggers server fallback when signed in', () async {
      var serverCalled = false;
      debugIsSignedInOverride = () => true;
      debugLocalSearchInOverride = ({required query, required source}) async =>
          const <Track>[];
      debugServerSearchOverride = ({required query, required source}) async {
        serverCalled = true;
        return [
          {
            'source': 'spotify',
            'id': '0KZi2EIPlUGzm75Mcp9MGo',
            'title': 'Save That Shit',
            'artist': 'Lil Peep',
            'duration_sec': 231.0,
          },
        ];
      };

      final res = await searchWithSelectedSource(
        query: 'save that shit',
        source: 'spotify',
      );
      expect(serverCalled, isTrue);
      expect(res.length, 1);
      expect(res.first.durationSec, closeTo(231.0, 0.01));
    });

    test('local Spotify success skips server fallback completely', () async {
      var serverCalled = false;
      debugIsSignedInOverride = () => true;
      debugLocalSearchInOverride = ({required query, required source}) async =>
          [_track('spotify', '4jvjzW7Hm0yK4LvvE0Paz9', 'Local Hit')];
      debugServerSearchOverride = ({required query, required source}) async {
        serverCalled = true;
        return const [];
      };

      final res = await searchWithSelectedSource(
        query: 'local hit',
        source: 'spotify',
      );
      expect(serverCalled, isFalse);
      expect(res.single.title, 'Local Hit');
    });

    test('rethrows original Spotify error when signed out or server offline', () async {
      var serverCalled = false;
      debugIsSignedInOverride = () => false;
      debugLocalSearchInOverride = ({required query, required source}) async {
        throw Exception(
          'network error: Spotify: недоступен из вашей сети (геоблок/VPN)',
        );
      };
      debugServerSearchOverride = ({required query, required source}) async {
        serverCalled = true;
        return const [];
      };

      await expectLater(
        () => searchWithSelectedSource(query: 'kino', source: 'spotify'),
        throwsA(
          predicate<Object>(
            (e) =>
                friendlyError(e) ==
                'Spotify недоступен из твоей сети — войди в аккаунт для поиска через сервер или включи VPN',
          ),
        ),
      );
      expect(serverCalled, isFalse);

      // Signed in, but server is also offline -> rethrows original 429.
      debugIsSignedInOverride = () => true;
      debugLocalSearchInOverride = ({required query, required source}) async {
        throw Exception('network error: Spotify: слишком много запросов (429)');
      };
      debugServerSearchOverride = ({required query, required source}) async {
        serverCalled = true;
        throw ApiException('network');
      };

      await expectLater(
        () => searchWithSelectedSource(query: 'kino', source: 'spotify'),
        throwsA(
          predicate<Object>(
            (e) =>
                friendlyError(e) ==
                'Spotify временно ограничил запросы — подожди минуту и попробуй снова',
          ),
        ),
      );
      expect(serverCalled, isTrue);
    });

    test('custom preset interleaves local SoundCloud with server-rescued Spotify tracks', () async {
      customSearchPreset.value = const CustomSearchPreset(
        name: 'SC + SP',
        sources: ['soundcloud', 'spotify'],
      );
      debugIsSignedInOverride = () => true;
      debugLocalSearchInOverride = ({required query, required source}) async {
        if (source == 'soundcloud') {
          return [_track('soundcloud', 'https://soundcloud.com/a/1', 'SC Track')];
        }
        throw Exception('network error: Spotify: слишком много запросов (429)');
      };
      debugServerSearchOverride = ({required query, required source}) async {
        expect(source, 'spotify');
        return [
          {
            'source': 'spotify',
            'id': '4jvjzW7Hm0yK4LvvE0Paz9',
            'title': 'SP Track',
            'artist': 'Artist',
            'duration_sec': 205.0,
          },
        ];
      };

      final res = await searchWithSelectedSource(
        query: 'night',
        source: 'custom',
      );
      expect(
        res.map((t) => '${t.source}:${t.title}').toList(),
        ['soundcloud:SC Track', 'spotify:SP Track'],
      );
      expect(res[1].durationSec, closeTo(205.0, 0.01));
    });

    test('local YouTube timeout falls back to server YouTube search when signed in', () async {
      final serverCalls = <(String, String)>[];
      debugIsSignedInOverride = () => true;
      debugLocalSearchInOverride = ({required query, required source}) async {
        throw Exception('network error: connection timed out');
      };
      debugServerSearchOverride = ({required query, required source}) async {
        serverCalls.add((query, source));
        return [
          {
            'source': 'youtube',
            'id': 'dQw4w9WgXcQ',
            'title': 'Never Gonna Give You Up',
            'artist': 'Rick Astley',
            'duration_sec': 213.0,
          },
        ];
      };

      final res = await searchWithSelectedSource(
        query: 'rick astley',
        source: 'youtube',
      );
      expect(serverCalls, [('rick astley', 'youtube')]);
      expect(res.single.source, 'youtube');
      expect(res.single.durationSec, closeTo(213.0, 0.01));
    });

    test('fetchArtistServerFallback hydrates server Spotify artist profile', () async {
      debugIsSignedInOverride = () => true;
      debugServerArtistOverride = ({required name, required source}) async => {
            'name': 'Lil Peep',
            'source': 'spotify',
            'avatar': 'https://image-cdn-ak.spotifycdn.com/image/avatar',
            'followers': null,
            'tracks': [
              {
                'source': 'spotify',
                'id': '4jvjzW7Hm0yK4LvvE0Paz9',
                'title': 'Star Shopping',
                'artist': 'Lil Peep',
                'duration_sec': 142.0,
              },
            ],
          };

      final hit = await fetchArtistServerFallback('лил пип', source: 'spotify');
      expect(hit, isNotNull);
      expect(hit!.$1.name, 'Lil Peep');
      expect(hit.$2, 'spotify');
      expect(hit.$1.tracks.single.durationSec, closeTo(142.0, 0.01));

      debugIsSignedInOverride = () => false;
      expect(
        await fetchArtistServerFallback('лил пип', source: 'spotify'),
        isNull,
      );
    });
  });

  group('Api server search, rescue & artist methods', () {
    test('returns empty immediately when signed out without HTTP calls', () async {
      var httpCalls = 0;
      Api.setHttpClientForTest(
        MockClient((req) async {
          httpCalls++;
          return http.Response('{}', 200);
        }),
      );

      expect(
        await Api.instance.searchMusicServer(query: 'peep', source: 'spotify'),
        isEmpty,
      );
      expect(
        await Api.instance.rescueImportTracks([
          {'title': 'Song', 'artist': 'Artist', 'duration_sec': 200},
        ]),
        isEmpty,
      );
      expect(
        await Api.instance.fetchArtistServer(name: 'Lil Peep', source: 'spotify'),
        isNull,
      );
      expect(httpCalls, 0);
    });

    test('searchMusicServer sends Bearer auth and extracts tracks', () async {
      await Api.instance.debugSaveSession('tok_test_123', {'id': 7, 'username': 'u'});
      late http.Request captured;
      Api.setHttpClientForTest(
        MockClient((req) async {
          captured = req;
          return http.Response(
            jsonEncode({
              'tracks': [
                {
                  'source': 'spotify',
                  'id': '4jvjzW7Hm0yK4LvvE0Paz9',
                  'title': 'Awful Things',
                  'artist': 'Lil Peep',
                  'artwork': 'https://image-cdn-ak.spotifycdn.com/image/abc',
                  'duration_sec': 214.0,
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );

      final list = await Api.instance.searchMusicServer(
        query: 'lil peep',
        source: 'spotify',
      );
      expect(captured.method, 'GET');
      expect(captured.url.path, '/api/music/search');
      expect(captured.url.queryParameters['q'], 'lil peep');
      expect(captured.url.queryParameters['source'], 'spotify');
      expect(captured.headers['Authorization'], 'Bearer tok_test_123');
      expect(list.length, 1);
      expect(list.first['title'], 'Awful Things');
      expect(list.first['duration_sec'], 214.0);
    });

    test('rescueImportTracks chunks into <=40 batches, offsets global indices, and survives partial batch errors', () async {
      await Api.instance.debugSaveSession('tok_rescue_99', {'id': 9, 'username': 'r'});
      final batchSizes = <int>[];
      var callNum = 0;
      Api.setHttpClientForTest(
        MockClient((req) async {
          expect(req.method, 'POST');
          expect(req.url.path, '/api/import/rescue');
          expect(req.headers['Authorization'], 'Bearer tok_rescue_99');
          final body = jsonDecode(req.body) as Map<String, dynamic>;
          final items = body['items'] as List;
          batchSizes.add(items.length);
          final idx = callNum++;
          if (idx == 1) {
            // Simulate transient server 502 on batch #2 -> must not crash!
            return http.Response('{"error":"upstream"}', 502);
          }
          return http.Response(
            jsonEncode({
              'matched': [
                {
                  'index': 0,
                  'source': 'youtube',
                  'id': 'vid_$idx',
                  'title': 'Rescued $idx',
                  'artist': 'Artist',
                  'artwork': null,
                  'duration_sec': 195.0,
                },
                {
                  'index': items.length - 1,
                  'source': 'soundcloud',
                  'id': 'https://soundcloud.com/u/t$idx',
                  'title': 'Last $idx',
                  'artist': 'Artist',
                  'artwork': null,
                  'duration_sec': 210.0,
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );

      final items = List.generate(
        85,
        (i) => {'title': 'Track $i', 'artist': 'Artist $i', 'duration_sec': 180.0},
      );
      final rescued = await Api.instance.rescueImportTracks(items);

      // 85 items => 40 + 40 + 5
      expect(batchSizes, [40, 40, 5]);
      // Batch 0 matched indices 0 & 39; Batch 1 failed cleanly; Batch 2 matched global 80 & 84.
      expect(
        rescued.map((m) => m['index']).toList(),
        [0, 39, 80, 84],
      );
      expect(rescued[2]['id'], 'vid_2');
      expect(rescued[3]['title'], 'Last 2');
    });

    test('fetchArtistServer hits GET /api/music/artist with Bearer token', () async {
      await Api.instance.debugSaveSession('tok_art_1', {'id': 11, 'username': 'a'});
      late http.Request captured;
      Api.setHttpClientForTest(
        MockClient((req) async {
          captured = req;
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'name': 'Кино',
                'source': 'spotify',
                'tracks': [],
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );

      final res = await Api.instance.fetchArtistServer(
        name: 'Кино',
        source: 'spotify',
      );
      expect(captured.url.path, '/api/music/artist');
      expect(captured.url.queryParameters['name'], 'Кино');
      expect(captured.url.queryParameters['source'], 'spotify');
      expect(captured.headers['Authorization'], 'Bearer tok_art_1');
      expect(res?['name'], 'Кино');
    });
  });

  group('friendlyError clear Russian messages', () {
    test('maps Spotify 429, geo-block/403/451, not-found, and generic network errors', () {
      expect(
        friendlyError(Exception('network error: Spotify: слишком много запросов (429)')),
        'Spotify временно ограничил запросы — подожди минуту и попробуй снова',
      );
      expect(
        friendlyError(Exception('Spotify GQL 429 Too Many Requests')),
        'Spotify временно ограничил запросы — подожди минуту и попробуй снова',
      );
      expect(
        friendlyError(Exception('network error: Spotify: недоступен из вашей сети (геоблок/VPN)')),
        'Spotify недоступен из твоей сети — войди в аккаунт для поиска через сервер или включи VPN',
      );
      expect(
        friendlyError(Exception('HTTP 403 Forbidden')),
        'Spotify недоступен из твоей сети — войди в аккаунт для поиска через сервер или включи VPN',
      );
      expect(
        friendlyError(Exception('HTTP 451 Unavailable For Legal Reasons')),
        'Spotify недоступен из твоей сети — войди в аккаунт для поиска через сервер или включи VPN',
      );
      expect(
        friendlyError(Exception('ничего не нашлось')),
        'Ничего не нашлось',
      );
      expect(
        friendlyError(Exception('network error: error sending request')),
        'Нет связи с сервисом — проверь интернет и попробуй ещё раз',
      );
    });
  });

  group('DesktopSearchView error surfacing', () {
    testWidgets('shows friendly Spotify error instead of silently rendering empty state', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      mockCore.settings[kSearchSourceLastSettingKey] = 'spotify';
      debugIsSignedInOverride = () => false;
      debugLocalSearchInOverride = ({required query, required source}) async {
        throw Exception('network error: Spotify: слишком много запросов (429)');
      };

      final nav = DesktopNavController();
      addTearDown(nav.dispose);
      nav.setSearchQuery('lil peep');

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: DesktopNavScope(
            nav: nav,
            child: Scaffold(
              body: DesktopSearchView(
                nav: nav,
                submitSeq: 1,
                onClearSearch: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(
        find.text(
          'Spotify временно ограничил запросы — подожди минуту и попробуй снова',
        ),
        findsOneWidget,
      );
      expect(find.text('Ничего не найдено'), findsNothing);
      expect(tester.takeException(), isNull);
    });
  });
}
