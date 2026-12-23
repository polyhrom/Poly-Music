import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/artist_page.dart'
    show ArtistPage, findArtist, openArtist;
import 'package:poly_music/audio.dart' show PolyAudioHandler, PolyPlayerView;
import 'package:poly_music/desktop/desktop_search_and_detail_views.dart'
    show DesktopArtistView;
import 'package:poly_music/desktop/desktop_theme_tokens.dart'
    show DesktopNavController, DesktopNavScope, DesktopNavTab;
import 'package:poly_music/i18n.dart' show appLang;
import 'package:poly_music/main.dart' as app_main;
import 'package:poly_music/search_source_preset.dart';
import 'package:poly_music/src/rust/api/core.dart' show Artist, Track;
import 'package:poly_music/src/rust/api/library.dart' show FollowedArtist;
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart'
    show flowDarkPresetId, themePreset;
import 'package:poly_music/web_core.dart';

class _StubPlayer implements PolyPlayerView {
  @override
  bool get playing => false;

  @override
  Stream<bool> get playingStream => const Stream<bool>.empty();

  @override
  int? get currentIndex => null;

  @override
  Stream<int?> get currentIndexStream => const Stream<int?>.empty();

  @override
  Duration get position => Duration.zero;

  @override
  Stream<Duration> get positionStream => const Stream<Duration>.empty();

  @override
  Duration? get duration => null;

  @override
  Stream<Duration?> get durationStream => const Stream<Duration?>.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubArtistAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler
    implements PolyAudioHandler {
  final _StubPlayer _player = _StubPlayer();

  @override
  PolyPlayerView get player => _player;

  @override
  bool isWave = false;

  @override
  List<Track> tracks = const [];

  @override
  String? loopKey;

  @override
  bool loopOn(Track t) => false;

  @override
  Track? get current => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MockArtistRustCore extends WebRustCore {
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
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async => const [];

  @override
  Future<List<Track>> crateApiLibraryFavorites() async => const [];
}

Track _spTrack({
  String id = '4jvjzW7Hm0yK4LvvE0Paz9',
  String title = 'Star Shopping',
  String artist = 'Lil Peep',
}) =>
    Track(
      source: 'spotify',
      id: id,
      title: title,
      artist: artist,
      artwork: 'https://image-cdn-ak.spotifycdn.com/image/ab67616d',
      durationSec: 142.0,
      url: 'http://127.0.0.1:45678/t/tok/spotify/$id',
    );

void main() {
  late _MockArtistRustCore mockCore;

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    mockCore = _MockArtistRustCore();
    RustLib.initMock(api: mockCore);
    app_main.audio = _StubArtistAudioHandler();
  });

  setUp(() async {
    appLang.value = 'ru';
    themePreset.value = flowDarkPresetId;
    mockCore.settings.clear();
    resetSearchSourcePresetForTest();
    Api.instance.debugSecureRead = (_) async => null;
    Api.instance.debugSecureWrite = (_, _) async {};
    Api.instance.debugSecureDelete = (_) async {};
    Api.instance.debugFallbackDirProvider = () async => Directory.systemTemp;
    await Api.instance.clearSession();
    Api.resetHttpClient();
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
          url: 'http://127.0.0.1:41234/t/tok/$source/$id',
        );
  });

  tearDown(() async {
    resetSearchSourcePresetForTest();
    await Api.instance.clearSession();
    Api.resetHttpClient();
  });

  group('Ticket #45 — normalizeArtistSource & server fallback', () {
    test('normalizeArtistSource preserves spotify, youtube, soundcloud', () {
      expect(normalizeArtistSource('spotify'), 'spotify');
      expect(normalizeArtistSource('Spotify '), 'spotify');
      expect(normalizeArtistSource('youtube'), 'youtube');
      expect(normalizeArtistSource('soundcloud'), 'soundcloud');
      expect(normalizeArtistSource('bandcamp'), 'soundcloud');
      expect(normalizeArtistSource(null), 'soundcloud');
      expect(normalizeArtistSource('', fallback: 'spotify'), 'spotify');
    });

    test(
      'loadArtistWithServerFallback falls back to server when local Spotify throws',
      () async {
        final localCalls = <(String, String)>[];
        final serverCalls = <(String, String)>[];
        debugIsSignedInOverride = () => true;
        debugLocalArtistOverride = ({
          required String source,
          required String name,
          String? seedId,
        }) async {
          localCalls.add((source, name));
          throw Exception('Spotify GQL HTTP 401 Unauthorized');
        };
        debugServerArtistOverride = ({
          required String name,
          required String source,
        }) async {
          serverCalls.add((source, name));
          return {
            'name': 'Lil Peep',
            'source': 'spotify',
            'avatar': 'https://image-cdn-ak.spotifycdn.com/image/peep',
            'followers': '15200000',
            'tracks': [
              {
                'source': 'spotify',
                'id': '4jvjzW7Hm0yK4LvvE0Paz9',
                'title': 'Star Shopping',
                'artist': 'Lil Peep',
                'artwork': 'https://image-cdn-ak.spotifycdn.com/image/star',
                'duration_sec': 142.5,
              },
            ],
          };
        };

        final res = await loadArtistWithServerFallback(
          source: 'spotify',
          name: 'Lil Peep',
        );

        expect(localCalls, [('spotify', 'Lil Peep')]);
        expect(serverCalls, [('spotify', 'Lil Peep')]);
        expect(res.name, 'Lil Peep');
        expect(res.tracks.length, 1);
        expect(res.tracks.single.source, 'spotify');
        expect(res.tracks.single.title, 'Star Shopping');
        expect(res.tracks.single.durationSec, closeTo(142.5, 0.01));
        expect(
          res.tracks.single.url,
          'http://127.0.0.1:41234/t/tok/spotify/4jvjzW7Hm0yK4LvvE0Paz9',
        );
      },
    );

    test(
      'loadArtistWithServerFallback falls back to server when local Spotify returns empty tracks',
      () async {
        var serverCalled = false;
        debugIsSignedInOverride = () => true;
        debugLocalArtistOverride = ({
          required String source,
          required String name,
          String? seedId,
        }) async =>
            const Artist(name: 'Lil Peep', tracks: <Track>[]);
        debugServerArtistOverride = ({
          required String name,
          required String source,
        }) async {
          serverCalled = true;
          return {
            'name': 'Lil Peep',
            'source': 'spotify',
            'tracks': [
              {
                'source': 'spotify',
                'id': '0KZi2EIPlUGzm75Mcp9MGo',
                'title': 'Save That Shit',
                'artist': 'Lil Peep',
                'duration_sec': 231.0,
              },
            ],
          };
        };

        final res = await loadArtistWithServerFallback(
          source: 'spotify',
          name: 'Lil Peep',
        );
        expect(serverCalled, isTrue);
        expect(res.tracks.single.title, 'Save That Shit');
      },
    );

    test(
      'loadArtistWithServerFallback skips server when local Spotify succeeds or user is signed out',
      () async {
        var serverCalls = 0;
        debugIsSignedInOverride = () => true;
        debugLocalArtistOverride = ({
          required String source,
          required String name,
          String? seedId,
        }) async =>
            Artist(name: name, tracks: [_spTrack()]);
        debugServerArtistOverride = ({
          required String name,
          required String source,
        }) async {
          serverCalls++;
          return null;
        };

        final ok = await loadArtistWithServerFallback(
          source: 'spotify',
          name: 'Lil Peep',
        );
        expect(ok.tracks.single.title, 'Star Shopping');
        expect(serverCalls, 0);

        // Signed out: never hits server even when local fails.
        debugIsSignedInOverride = () => false;
        debugLocalArtistOverride = ({
          required String source,
          required String name,
          String? seedId,
        }) async {
          throw Exception('Spotify geo-blocked');
        };
        await expectLater(
          () => loadArtistWithServerFallback(
            source: 'spotify',
            name: 'Lil Peep',
          ),
          throwsException,
        );
        expect(serverCalls, 0);
      },
    );

    test(
      'findArtist tries Spotify server fallback before downgrading to YouTube/SoundCloud',
      () async {
        final seenLocalSources = <String>[];
        debugIsSignedInOverride = () => true;
        debugLocalArtistOverride = ({
          required String source,
          required String name,
          String? seedId,
        }) async {
          seenLocalSources.add(source);
          if (source == 'spotify') {
            throw Exception('Spotify 401');
          }
          return Artist(name: name, tracks: const []);
        };
        debugServerArtistOverride = ({
          required String name,
          required String source,
        }) async =>
            {
              'name': 'Lil Peep',
              'source': 'spotify',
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

        final hit = await findArtist('Lil Peep', 'spotify');
        expect(hit, isNotNull);
        expect(hit!.$2, 'spotify');
        expect(seenLocalSources, ['spotify']);
        expect(hit.$1.tracks.single.title, 'Star Shopping');
      },
    );
  });

  group('Ticket #45 — Mobile & Desktop widget navigation and fallback', () {
    testWidgets(
      'openArtist on mobile from a spotify track opens ArtistPage on spotify and populates via server fallback',
      (tester) async {
        final requestedLocalSources = <String>[];
        debugIsSignedInOverride = () => true;
        debugLocalArtistOverride = ({
          required String source,
          required String name,
          String? seedId,
        }) async {
          requestedLocalSources.add(source);
          throw Exception('Spotify 401');
        };
        debugServerArtistOverride = ({
          required String name,
          required String source,
        }) async =>
            {
              'name': 'Lil Peep',
              'source': 'spotify',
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

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: Scaffold(
              body: Builder(
                builder: (ctx) => TextButton(
                  onPressed: () => openArtist(ctx, _spTrack()),
                  child: const Text('Open Spotify Artist'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open Spotify Artist'));
        await tester.pumpAndSettle();

        final page = tester.widget<ArtistPage>(find.byType(ArtistPage));
        expect(page.source, 'spotify');
        expect(requestedLocalSources, ['spotify']);
        expect(find.text('Spotify'), findsWidgets);
        expect(find.text('Star Shopping'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'openArtist on desktop preserves spotify and DesktopArtistView loads tracks via server fallback',
      (tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final requestedLocalSources = <String>[];
        debugIsSignedInOverride = () => true;
        debugLocalArtistOverride = ({
          required String source,
          required String name,
          String? seedId,
        }) async {
          requestedLocalSources.add(source);
          return const Artist(name: 'Lil Peep', tracks: <Track>[]);
        };
        debugServerArtistOverride = ({
          required String name,
          required String source,
        }) async =>
            {
              'name': 'Lil Peep',
              'source': 'spotify',
              'tracks': [
                {
                  'source': 'spotify',
                  'id': '4jvjzW7Hm0yK4LvvE0Paz9',
                  'title': 'Awful Things',
                  'artist': 'Lil Peep',
                  'duration_sec': 214.0,
                },
              ],
            };

        final nav = DesktopNavController();
        addTearDown(nav.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: DesktopNavScope(
              nav: nav,
              child: Scaffold(
                body: ListenableBuilder(
                  listenable: nav,
                  builder: (ctx, _) {
                    if (nav.tab == DesktopNavTab.artist) {
                      return DesktopArtistView(
                        nav: nav,
                        artistName: nav.activeArtistName ?? '',
                        source: nav.activeArtistSource,
                      );
                    }
                    return TextButton(
                      onPressed: () => openArtist(ctx, _spTrack()),
                      child: const Text('Open Desktop Spotify Artist'),
                    );
                  },
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open Desktop Spotify Artist'));
        await tester.pumpAndSettle();

        expect(nav.tab, DesktopNavTab.artist);
        expect(nav.activeArtistSource, 'spotify');
        expect(requestedLocalSources, ['spotify']);
        expect(find.text('Spotify'), findsWidgets);
        expect(find.text('Awful Things'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );
  });
}
