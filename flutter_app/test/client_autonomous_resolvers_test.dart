import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:poly_music/album_page.dart';
import 'package:poly_music/anim_settings.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/app_gradient.dart';
import 'package:poly_music/client_album_resolver.dart';
import 'package:poly_music/client_catalog_utils.dart';
import 'package:poly_music/client_lyrics_resolver.dart';
import 'package:poly_music/desktop/desktop_motion.dart';
import 'package:poly_music/desktop/desktop_theme_tokens.dart';
import 'package:poly_music/lyric_hit.dart';
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/theme.dart';
import 'package:poly_music/wave_collections.dart';

Track _makeTrack({
  String id = 'dQw4w9WgXcQ',
  String source = 'youtube',
  String title = 'Blinding Lights',
  String artist = 'The Weeknd',
  double durationSec = 200.0,
  String? artwork = 'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg',
}) =>
    Track(
      id: id,
      source: source,
      title: title,
      artist: artist,
      durationSec: durationSec,
      artwork: artwork,
      url: source == 'youtube'
          ? 'https://www.youtube.com/watch?v=$id'
          : 'https://soundcloud.com/$id',
    );

void main() {
  setUp(() {
    debugDisableClientAlbumDiskCache = true;
    debugDisableClientLyricsDiskCache = true;
    debugClientAlbumHttp = null;
    debugClientAlbumSearch = null;
    debugClientAlbumTrackBuilder = null;
    debugClientLyricsHttp = null;
    debugAlbumFetcher = null;
    clearClientAlbumResolverState();
    clearClientLyricsResolverState();
    clearTrackAlbumCache();
    clearLyricsMemoryCache();
  });

  tearDown(() {
    debugClientAlbumHttp = null;
    debugClientAlbumSearch = null;
    debugClientAlbumTrackBuilder = null;
    debugClientLyricsHttp = null;
    debugAlbumFetcher = null;
    Api.instance.debugSecureRead = null;
    Api.instance.debugSecureWrite = null;
    Api.instance.debugSecureDelete = null;
    Api.instance.debugFallbackDirProvider = null;
    clearClientAlbumResolverState();
    clearClientLyricsResolverState();
    clearTrackAlbumCache();
    clearLyricsMemoryCache();
  });

  group('client_catalog_utils', () {
    test('crossScriptSim matches Cyrillic and Latin transliterations', () {
      expect(crossScriptSim('Ямакаси', 'YAMAKASI'), greaterThanOrEqualTo(0.85));
      expect(crossScriptSim('Мияги', 'Miyagi'), greaterThanOrEqualTo(0.75));
      expect(foldYo('Ёлка и ёжик'), 'Елка и ежик');
      expect(crossScriptSim('Blinding Lights', 'Completely Different'), lessThan(0.4));
    });

    test('scoreCollectionPreference favors studio albums over singles & compilations', () {
      final studio = scoreCollectionPreference(
        'Blinding Lights',
        'Blinding Lights',
        'After Hours',
        14,
      );
      final single = scoreCollectionPreference(
        'Blinding Lights',
        'Blinding Lights',
        'Blinding Lights - Single',
        1,
      );
      final greatestHits = scoreCollectionPreference(
        'Blinding Lights',
        'Blinding Lights',
        'The Highlights (Greatest Hits)',
        18,
      );
      expect(studio, greaterThan(single));
      expect(studio, greaterThan(greatestHits));
    });

    test('hiresCatalogArt upgrades known CDN thumbnails and rejects untrusted hosts', () {
      expect(
        hiresCatalogArt(
          'https://is1-ssl.mzstatic.com/image/thumb/Music/v4/a/100x100bb.jpg',
        ),
        'https://is1-ssl.mzstatic.com/image/thumb/Music/v4/a/600x600bb.jpg',
      );
      expect(
        hiresCatalogArt(
          'https://lh3.googleusercontent.com/abc123=w120-h120-l90-rj',
        ),
        'https://lh3.googleusercontent.com/abc123=w800-h800-l90-rj',
      );
      expect(
        hiresCatalogArt('https://i1.sndcdn.com/artworks-001-large.jpg'),
        'https://i1.sndcdn.com/artworks-001-t500x500.jpg',
      );
      expect(hiresCatalogArt('https://evil.example.com/pic.jpg'), isNull);
    });

    test('analyzeTrackQuery cleans YouTube/SoundCloud noise and extracts artist', () {
      final q = analyzeTrackQuery(
        'The Weeknd - Blinding Lights (Official Music Video)',
        'Random Uploads TV',
      );
      expect(q.artist.toLowerCase(), contains('weeknd'));
      expect(q.track.toLowerCase(), 'blinding lights');
      expect(looksLikeUploader('Random Uploads TV'), isTrue);
    });
  });

  group('client_album_resolver', () {
    test('parseYtmAlbumBrowseClient prefers album header art over artist strapline avatar', () async {
      debugClientAlbumTrackBuilder = ({
        required source,
        required id,
        required title,
        required artist,
        artwork,
      }) async =>
          _makeTrack(
            id: id,
            source: source,
            title: title,
            artist: artist,
            artwork: artwork,
          );

      final browseJson = <String, dynamic>{
        'header': {
          'musicResponsiveHeaderRenderer': {
            'title': {
              'runs': [
                {'text': 'After Hours'},
              ],
            },
            'straplineTextOne': {
              'runs': [
                {'text': 'The Weeknd'},
              ],
            },
            'straplineThumbnail': {
              'musicThumbnailRenderer': {
                'thumbnail': {
                  'thumbnails': [
                    {'url': 'https://lh3.googleusercontent.com/artist_avatar=w544-h544-l90-rj'},
                  ],
                },
              },
            },
            'thumbnail': {
              'musicThumbnailRenderer': {
                'thumbnail': {
                  'thumbnails': [
                    {'url': 'https://lh3.googleusercontent.com/album_cover_real=w226-h226-l90-rj'},
                  ],
                },
              },
            },
            'subtitle': {
              'runs': [
                {'text': 'Album'},
                {'text': ' • '},
                {'text': '2020'},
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
                        {
                          'musicResponsiveListItemRenderer': {
                            'playlistItemData': {'videoId': 'vidTrack0001'},
                            'flexColumns': [
                              {
                                'musicResponsiveListItemFlexColumnRenderer': {
                                  'text': {
                                    'runs': [
                                      {'text': 'Alone Again'},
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
                                      {'text': '4:10'},
                                    ],
                                  },
                                },
                              },
                            ],
                          },
                        },
                        {
                          'musicResponsiveListItemRenderer': {
                            'playlistItemData': {'videoId': 'dQw4w9WgXcQ'},
                            'flexColumns': [
                              {
                                'musicResponsiveListItemFlexColumnRenderer': {
                                  'text': {
                                    'runs': [
                                      {'text': 'Blinding Lights'},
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
                                      {'text': '3:20'},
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

      final seed = _makeTrack();
      final alb = await parseYtmAlbumBrowseClient('MPREb_test1', browseJson, seed);
      expect(alb, isNotNull);
      expect(alb!.title, 'After Hours');
      expect(alb.artist, 'The Weeknd');
      expect(alb.year, 2020);
      expect(alb.artwork, contains('album_cover_real=w800-h800-l90-rj'));
      expect(alb.artwork, isNot(contains('artist_avatar')));
      expect(alb.tracks.length, 2);
      expect(alb.seedIndex, 1);
    });

    test('iTunes & Deezer discovery merges cross-script studio album candidates', () {
      final seedQ = analyzeTrackQuery('Ямакаси', 'Miyagi & Andy Panda');
      final itunesJson = {
        'results': [
          {
            'trackName': 'YAMAKASI',
            'artistName': 'Miyagi & Andy Panda',
            'collectionName': 'YAMAKASI',
            'collectionId': 152300001,
            'trackCount': 9,
            'trackTimeMillis': 224000,
          },
          {
            'trackName': 'YAMAKASI',
            'artistName': 'Miyagi & Andy Panda',
            'collectionName': 'YAMAKASI - Single',
            'collectionId': 152300002,
            'trackCount': 1,
            'trackTimeMillis': 224000,
          },
        ],
      };
      final deezerJson = {
        'data': [
          {
            'title': 'YAMAKASI',
            'duration': 224,
            'artist': {'name': 'Miyagi & Andy Panda'},
            'album': {'id': 160900001, 'title': 'YAMAKASI'},
          },
        ],
      };

      final it = parseItunesSearchCandidatesClient(
        itunesJson,
        'RU',
        seedQ,
        'Ямакаси',
        224.0,
      );
      final dz = parseDeezerSearchCandidatesClient(
        deezerJson,
        seedQ,
        'Ямакаси',
        224.0,
      );
      final merged = mergeBridgeCandidatesClient(
        [...it, ...dz],
        preferCyrillic: true,
      );

      expect(merged, isNotEmpty);
      expect(merged.first.albumTitle, 'YAMAKASI');
      expect(merged.first.itunesCollectionId, 152300001);
      expect(merged.first.deezerAlbumId, 160900001);
      expect(merged.first.trackCount, 9);
    });

    test('resolveAlbumLocally upgrades SoundCloud seed via iTunes lookup & local track matching', () async {
      final scSeed = _makeTrack(
        id: 'https://soundcloud.com/weeknd/blinding-lights',
        source: 'soundcloud',
        title: 'Blinding Lights',
        artist: 'The Weeknd',
        durationSec: 200.0,
        artwork: 'https://i1.sndcdn.com/artworks-0001-t500x500.jpg',
      );

      debugClientAlbumHttp = MockClient((req) async {
        final host = req.url.host;
        final path = req.url.path;

        if (host == 'itunes.apple.com' && path == '/search') {
          return http.Response(
            jsonEncode({
              'results': [
                {
                  'trackName': 'Blinding Lights',
                  'artistName': 'The Weeknd',
                  'collectionName': 'After Hours',
                  'collectionId': 1499378108,
                  'trackCount': 3,
                  'trackTimeMillis': 200000,
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }

        if (host == 'itunes.apple.com' && path == '/lookup') {
          return http.Response(
            jsonEncode({
              'results': [
                {
                  'wrapperType': 'collection',
                  'collectionId': 1499378108,
                  'collectionName': 'After Hours',
                  'artistName': 'The Weeknd',
                  'artworkUrl100':
                      'https://is1-ssl.mzstatic.com/image/thumb/Music/v4/after/100x100bb.jpg',
                  'releaseDate': '2020-03-20T07:00:00Z',
                  'trackCount': 3,
                },
                {
                  'wrapperType': 'track',
                  'kind': 'song',
                  'trackName': 'Alone Again',
                  'artistName': 'The Weeknd',
                  'discNumber': 1,
                  'trackNumber': 1,
                  'trackTimeMillis': 250000,
                },
                {
                  'wrapperType': 'track',
                  'kind': 'song',
                  'trackName': 'Blinding Lights',
                  'artistName': 'The Weeknd',
                  'discNumber': 1,
                  'trackNumber': 2,
                  'trackTimeMillis': 200000,
                },
                {
                  'wrapperType': 'track',
                  'kind': 'song',
                  'trackName': 'Save Your Tears',
                  'artistName': 'The Weeknd',
                  'discNumber': 1,
                  'trackNumber': 3,
                  'trackTimeMillis': 215000,
                },
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }

        // Simulate Deezer empty + YouTube Music unavailable (blocked ISP)
        return http.Response('{}', 404);
      });

      final catalogTracks = <String, Track>{
        'alone again': _makeTrack(
          id: 'https://soundcloud.com/weeknd/alone-again',
          source: 'soundcloud',
          title: 'Alone Again',
          artist: 'The Weeknd',
          durationSec: 250.0,
        ),
        'save your tears': _makeTrack(
          id: 'https://soundcloud.com/weeknd/save-your-tears',
          source: 'soundcloud',
          title: 'Save Your Tears',
          artist: 'The Weeknd',
          durationSec: 215.0,
        ),
      };

      debugClientAlbumSearch = (query, source) async {
        final low = query.toLowerCase();
        final out = <Track>[];
        if (low.contains('after hours')) {
          out.addAll(catalogTracks.values);
        } else {
          for (final e in catalogTracks.entries) {
            if (low.contains(e.key)) out.add(e.value);
          }
        }
        return out;
      };

      // Works through `fetchTrackAlbum` end-to-end even while signed out of Poly server!
      expect(Api.instance.signedIn, isFalse);
      final album = await fetchTrackAlbum(scSeed);
      expect(album, isNotNull);
      expect(album!.title, 'After Hours');
      expect(album.artist, 'The Weeknd');
      expect(album.year, 2020);
      expect(album.artwork, contains('600x600bb.jpg'));
      expect(album.tracks.length, 3);
      expect(album.seedIndex, 1);
      // Seed track stays pinned verbatim at index 1.
      expect(album.tracks[1].id, scSeed.id);
    });
  });

  group('client_lyrics_resolver', () {
    test('resolves synced LRC directly from LRCLIB /api/get without calling Stage 2', () async {
      final hitHosts = <String>[];
      debugClientLyricsHttp = MockClient((req) async {
        hitHosts.add(req.url.host);
        if (req.url.host == 'lrclib.net' && req.url.path == '/api/get') {
          return http.Response(
            jsonEncode({
              'id': 9001,
              'trackName': 'Blinding Lights',
              'artistName': 'The Weeknd',
              'duration': 200.0,
              'instrumental': false,
              'syncedLyrics':
                  '[00:13.40] Yeah\n[00:27.10] I been tryna call\n[00:30.00] I been on my own for long enough\n',
              'plainLyrics': 'Yeah\nI been tryna call\nI been on my own for long enough',
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response('{}', 404);
      });

      final res = await fetchLyricsWithFallback(_makeTrack());
      expect(res, isNotNull);
      expect(res!.$2, 'LRCLIB');
      expect(res.$1.synced.length, 3);
      expect(res.$1.synced[1].text, 'I been tryna call');
      // Stage 2 (NetEase / Genius) must NOT have been called!
      expect(hitHosts, isNot(contains('music.163.com')));
      expect(hitHosts, isNot(contains('genius.com')));
    });

    test('Musixmatch cleaner drops truncated commercial previews & circuit breaker trips on 401', () async {
      const truncated =
          'Line 1\nLine 2\nLine 3\nLine 4\n******* This Lyrics is NOT for Commercial use *******\n(1409623456789)';
      expect(cleanMusixmatchLyrics(truncated), isNull);

      final full =
          '${List<String>.generate(14, (i) => 'Real lyric line ${i + 1}').join('\n')}\n'
          '******* This Lyrics is NOT for Commercial use *******';
      final cleaned = cleanMusixmatchLyrics(full);
      expect(cleaned, isNotNull);
      expect(cleaned, isNot(contains('Commercial')));

      var tokenCalls = 0;
      debugClientLyricsHttp = MockClient((req) async {
        if (req.url.host == 'apic-desktop.musixmatch.com' &&
            req.url.path.endsWith('/token.get')) {
          tokenCalls++;
          return http.Response(
            jsonEncode({
              'message': {
                'header': {'status_code': 401, 'hint': 'captcha'},
                'body': {},
              },
            }),
            200,
          );
        }
        return http.Response('{}', 404);
      });

      await resolveLyricsLocally(_makeTrack(id: 'brk1', title: 'Unknown A', artist: 'Artist A'));
      await resolveLyricsLocally(_makeTrack(id: 'brk2', title: 'Unknown B', artist: 'Artist B'));
      // Circuit breaker tripped after the first 401/captcha -> second call must not hit token.get!
      expect(tokenCalls, 1);
    });

    test('parses YouTube Music MPLY timedLyricsData and resolves end-to-end', () async {
      debugClientLyricsHttp = MockClient((req) async {
        if (req.url.host == 'music.youtube.com' && req.url.path.endsWith('/next')) {
          return http.Response(
            jsonEncode({
              'contents': {
                'tabs': [
                  {
                    'tabRenderer': {
                      'endpoint': {
                        'browseEndpoint': {'browseId': 'MPLYt_abc123'},
                      },
                    },
                  },
                ],
              },
            }),
            200,
          );
        }
        if (req.url.host == 'music.youtube.com' && req.url.path.endsWith('/browse')) {
          return http.Response(
            jsonEncode({
              'contents': {
                'timedLyricsData': [
                  {
                    'lyricLine': 'First YTM timed line',
                    'cueRange': {'startTimeMilliseconds': '12500'},
                  },
                  {
                    'lyricLine': 'Second YTM timed line',
                    'cueRange': {'startTimeMilliseconds': '18200'},
                  },
                ],
              },
            }),
            200,
          );
        }
        return http.Response('{}', 404);
      });

      final res = await resolveLyricsLocally(_makeTrack());
      expect(res, isNotNull);
      expect(res!.$2, 'YouTube Music');
      expect(res.$1.synced.length, 2);
      expect(res.$1.synced.first.timeSec, closeTo(12.5, 0.01));
      expect(res.$1.synced.last.text, 'Second YTM timed line');
    });

    test('Stage 2 resolves synced NetEase LRC when Stage 1 misses', () async {
      debugClientLyricsHttp = MockClient((req) async {
        if (req.url.host == 'music.163.com' && req.url.path == '/api/search/get') {
          return http.Response(
            jsonEncode({
              'result': {
                'songs': [
                  {
                    'id': 554433,
                    'name': 'Blinding Lights',
                    'duration': 200000,
                    'artists': [
                      {'name': 'The Weeknd'},
                    ],
                  },
                ],
              },
            }),
            200,
          );
        }
        if (req.url.host == 'music.163.com' && req.url.path == '/api/song/lyric') {
          return http.Response(
            jsonEncode({
              'lrc': {
                'lyric':
                    '[00:01.00]作词 : Abel Tesfaye\n[00:14.00]Yeah\n[00:27.00]I been tryna call\n[00:31.00]I been on my own for long enough\n',
              },
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response('{}', 404);
      });

      final res = await resolveLyricsLocally(_makeTrack(source: 'soundcloud', id: 'sc_ne_1'));
      expect(res, isNotNull);
      expect(res!.$2, 'NetEase');
      expect(res.$1.synced.length, 3);
      expect(res.$1.synced.first.text, 'Yeah');
    });

    test('Genius HTML extractor strips headers/excluded divs/Embed and rejects pseudo-artists', () async {
      const sampleHtml = '''
<html><body>
<div data-lyrics-container="true">
  <div data-exclude-from-selection="true">
    <div>24 Contributors</div>
    <div>Translations</div>
    <div>Blinding Lights Lyrics</div>
  </div>
  [Verse 1]<br/>
  I&#x27;ve been tryna call<br>
  I&#39;ve been on my own for long enough<br/>
  Maybe you can show me how to love, maybe<br/>
  You might also like<br/>
  I&#x27;m going through withdrawals42Embed
</div>
</body></html>
''';

      final extracted = extractGeniusLyricsFromHtml(sampleHtml);
      expect(extracted, isNotNull);
      expect(extracted, contains("I've been tryna call"));
      expect(extracted, contains("I'm going through withdrawals"));
      expect(extracted, isNot(contains('Contributors')));
      expect(extracted, isNot(contains('Translations')));
      expect(extracted, isNot(contains('You might also like')));
      expect(extracted, isNot(contains('Embed')));

      debugClientLyricsHttp = MockClient((req) async {
        if (req.url.host == 'genius.com' && req.url.path == '/api/search/song') {
          return http.Response(
            jsonEncode({
              'response': {
                'sections': [
                  {
                    'type': 'song',
                    'hits': [
                      {
                        'type': 'song',
                        'result': {
                          'title': 'Blinding Lights (Russian Translation)',
                          'primary_artist': {'name': 'Genius Russian Translations'},
                          'artist_names': 'Genius Russian Translations',
                          'url': 'https://genius.com/bad-translation-lyrics',
                        },
                      },
                      {
                        'type': 'song',
                        'result': {
                          'title': 'Blinding Lights',
                          'primary_artist': {'name': 'The Weeknd'},
                          'artist_names': 'The Weeknd',
                          'url': 'https://genius.com/the-weeknd-blinding-lights-lyrics',
                        },
                      },
                    ],
                  },
                ],
              },
            }),
            200,
          );
        }
        if (req.url.toString() ==
            'https://genius.com/the-weeknd-blinding-lights-lyrics') {
          return http.Response(sampleHtml, 200);
        }
        return http.Response('{}', 404);
      });

      final res = await resolveLyricsLocally(_makeTrack(source: 'soundcloud', id: 'sc_gen_1'));
      expect(res, isNotNull);
      expect(res!.$2, 'Genius');
      expect(res.$1.plain, contains("I've been tryna call"));
    });

    test('alt cycling switches across distinct providers (LRCLIB -> Musixmatch -> Genius)', () async {
      const sampleHtml = '''
<div data-lyrics-container="true">
  [Verse 1]<br/>
  Genius version line one<br/>
  Genius version line two<br/>
  Genius version line three<br/>
  Genius version line four
</div>
''';

      debugClientLyricsHttp = MockClient((req) async {
        if (req.url.host == 'lrclib.net' && req.url.path == '/api/get') {
          return http.Response(
            jsonEncode({
              'id': 77,
              'trackName': 'Blinding Lights',
              'artistName': 'The Weeknd',
              'duration': 200.0,
              'syncedLyrics':
                  '[00:10.00] LRCLIB line one\n[00:15.00] LRCLIB line two\n[00:20.00] LRCLIB line three\n',
            }),
            200,
          );
        }
        if (req.url.host == 'apic-desktop.musixmatch.com' &&
            req.url.path.endsWith('/token.get')) {
          return http.Response(
            jsonEncode({
              'message': {
                'header': {'status_code': 200},
                'body': {'user_token': 'tok_valid_123'},
              },
            }),
            200,
          );
        }
        if (req.url.host == 'apic-desktop.musixmatch.com' &&
            req.url.path.endsWith('/macro.subtitles.get')) {
          return http.Response(
            jsonEncode({
              'message': {
                'header': {'status_code': 200},
                'body': {
                  'macro_calls': {
                    'matcher.track.get': {
                      'message': {
                        'body': {
                          'track': {
                            'track_name': 'Blinding Lights',
                            'artist_name': 'The Weeknd',
                            'track_length': 200,
                            'instrumental': 0,
                          },
                        },
                      },
                    },
                    'track.subtitles.get': {
                      'message': {
                        'body': {
                          'subtitle_list': [
                            {
                              'subtitle': {
                                'subtitle_length': 200,
                                'subtitle_body':
                                    '[00:11.00] MXM line one\n[00:16.00] MXM line two\n[00:21.00] MXM line three\n',
                              },
                            },
                          ],
                        },
                      },
                    },
                  },
                },
              },
            }),
            200,
          );
        }
        if (req.url.host == 'genius.com' && req.url.path == '/api/search/song') {
          return http.Response(
            jsonEncode({
              'response': {
                'sections': [
                  {
                    'type': 'song',
                    'hits': [
                      {
                        'type': 'song',
                        'result': {
                          'title': 'Blinding Lights',
                          'primary_artist': {'name': 'The Weeknd'},
                          'artist_names': 'The Weeknd',
                          'url': 'https://genius.com/the-weeknd-blinding-lights-lyrics',
                        },
                      },
                    ],
                  },
                ],
              },
            }),
            200,
          );
        }
        if (req.url.host == 'genius.com') {
          return http.Response(sampleHtml, 200);
        }
        return http.Response('{}', 404);
      });

      final track = _makeTrack(source: 'soundcloud', id: 'sc_alt_1');
      final alt0 = await resolveLyricsLocally(track, alt: 0);
      final alt1 = await resolveLyricsLocally(track, refresh: true, alt: 1);
      final alt2 = await resolveLyricsLocally(track, refresh: true, alt: 2);

      expect(alt0?.$2, 'LRCLIB');
      expect(alt1?.$2, 'Musixmatch');
      expect(alt2?.$2, 'Genius');
    });
  });

  group('Linux AppImage session storage resilience (Api)', () {
    test('falls back to local file when FlutterSecureStorage throws libsecret error', () async {
      final tmpDir = await Directory.systemTemp.createTemp('poly_session_test_');
      try {
        Api.instance.debugFallbackDirProvider = () async => tmpDir;
        Api.instance.debugSecureRead = (_) async =>
            throw Exception('libsecret: No secret service daemon available');
        Api.instance.debugSecureWrite = (_, _) async =>
            throw Exception('libsecret: No secret service daemon available');
        Api.instance.debugSecureDelete = (_) async =>
            throw Exception('libsecret: No secret service daemon available');

        await Api.instance.debugSaveSession(
          'tok_appimage_secret_123',
          {'id': 42, 'username': 'linux_friend'},
        );
        // Wait briefly for fire-and-forget `_setUser` fallback write to finish.
        await Future<void>.delayed(const Duration(milliseconds: 50));

        expect(Api.instance.signedIn, isTrue);
        expect(Api.instance.account.value?.username, 'linux_friend');

        final fallbackFile = File(
          '${tmpDir.path}${Platform.pathSeparator}poly_session_fallback.json',
        );
        expect(await fallbackFile.exists(), isTrue);

        // Simulate app restart and restore from fallback file.
        final restored = await Api.instance.restore();
        expect(restored, isTrue);
        expect(Api.instance.token, 'tok_appimage_secret_123');
        expect(Api.instance.account.value?.username, 'linux_friend');

        // Sign-out clears the fallback file cleanly.
        await Api.instance.clearSession();
        expect(Api.instance.signedIn, isFalse);
        expect(await fallbackFile.exists(), isFalse);
      } finally {
        if (await tmpDir.exists()) {
          await tmpDir.delete(recursive: true);
        }
      }
    });
  });

  group('Instant «Собрано для тебя» daily mix cache & fast race', () {
    tearDown(() {
      debugMixFastRaceBudget = null;
      debugFastLocalMixBuilder = null;
      clearDailyMixMemoryCache();
    });

    test('returns yesterday stale cache in 0ms while upgrading today cache in background', () async {
      clearDailyMixMemoryCache();
      final yesterdayTrack = _makeTrack(id: 'yest1', title: 'Yesterday Hit');
      final todayTrack = _makeTrack(id: 'today1', title: 'Fresh Today Hit');
      seedDailyMixCacheForTest('daily', [yesterdayTrack], freshToday: false);

      final serverGate = Completer<List<Track>>();
      final verBefore = waveMixesCacheVersion.value;

      // Returns immediately with yesterday's cached mix even while server is blocked!
      final immediate = await testLoadDailyCachedMix('daily', () => serverGate.future);
      expect(immediate.map((t) => t.id), ['yest1']);

      // When background server finishes, today's fresh cache is populated & notifier bumps.
      serverGate.complete([todayTrack]);
      await Future<void>.delayed(const Duration(milliseconds: 30));

      expect(waveMixesCacheVersion.value, greaterThan(verBefore));
      final freshNow = await peekDailyCachedMix('daily');
      expect(freshNow.map((t) => t.id), ['today1']);
    });

    test('cold mix races slow server against fast local mix and upgrades cache later', () async {
      clearDailyMixMemoryCache();
      debugMixFastRaceBudget = const Duration(milliseconds: 60);
      final fastLocalTrack = _makeTrack(id: 'local_fast_1', title: 'Instant Local Pick');
      final slowServerTrack = _makeTrack(id: 'srv_slow_1', title: 'Server Scored Pick');
      debugFastLocalMixBuilder = (_) async => [fastLocalTrack];

      final slowServer = Completer<List<Track>>();
      final sw = Stopwatch()..start();
      final res = await testLoadDailyCachedMix('dejavu', () => slowServer.future);
      sw.stop();

      // Returned fast local pick right after the 60ms race budget (NOT waiting on slow server!).
      expect(res.map((t) => t.id), ['local_fast_1']);
      expect(sw.elapsedMilliseconds, lessThan(500));

      // Background server finishes later and persists into today's cache cleanly.
      slowServer.complete([slowServerTrack]);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final cachedToday = await peekDailyCachedMix('dejavu');
      expect(cachedToday.map((t) => t.id), ['srv_slow_1']);
    });
  });

  group('Vivid browser-style gradient mode (AppGradient + DesktopShellBackdrop)', () {
    test('AppGradient serializes vivid only when enabled and parses cleanly', () {
      const calm = AppGradient(mode: 'color', color: Color(0xFF8B6CFF));
      expect(calm.toJson().containsKey('vivid'), isFalse);
      expect(AppGradient.fromJson(calm.toJson()).vivid, isFalse);

      final vivid = calm.copyWith(vivid: true);
      expect(vivid.toJson()['vivid'], isTrue);
      final parsed = AppGradient.fromJson(vivid.toJson());
      expect(parsed.vivid, isTrue);
      expect(parsed.mode, 'color');
    });

    test('vividAmbientTone boosts saturation & lightness over smoothAmbientTone while capping white', () {
      const seed = Color(0xFF8B6CFF);
      final calmHsl = HSLColor.fromColor(smoothAmbientTone(seed));
      final vividHsl = HSLColor.fromColor(vividAmbientTone(seed));
      expect(vividHsl.lightness, greaterThan(calmHsl.lightness));
      expect(vividHsl.saturation, greaterThan(calmHsl.saturation));
      final whiteVivid = HSLColor.fromColor(vividAmbientTone(Colors.white));
      expect(whiteVivid.lightness, lessThanOrEqualTo(0.55));
    });

    testWidgets('DesktopShellBackdrop renders multi-lobe vivid glow & clearer panels while dialogs stay opaque', (tester) async {
      final prevGrad = appGradient.value;
      final prevAnim = animQuality.value;
      addTearDown(() {
        appGradient.value = prevGrad;
        animQuality.value = prevAnim;
      });

      animQuality.value = AnimationQuality.smooth;
      appGradient.value = const AppGradient(
        mode: 'color',
        color: Color(0xFF8B6CFF),
        vivid: true,
      );

      late Color mainBg;
      late Color dialogBg;
      late Color menuBg;

      await tester.pumpWidget(
        MaterialApp(
          theme: glassTheme(polyTheme(resolveAccentColor('violet')), vivid: true),
          home: DesktopShellBackdrop(
            artworkUrl: null,
            child: Builder(
              builder: (ctx) {
                mainBg = DesktopTokens.mainSurface(ctx);
                dialogBg = DesktopTokens.dialogSurface(ctx);
                menuBg = DesktopTokens.menuSurface(ctx);
                return const SizedBox.expand();
              },
            ),
          ),
        ),
      );
      await tester.pump();

      final glowPainters = find.byWidgetPredicate(
        (w) =>
            w is CustomPaint &&
            w.painter != null &&
            w.painter.runtimeType
                .toString()
                .contains('_SmoothEllipticalGlowPainter'),
      );
      expect(glowPainters, findsNWidgets(3));
      expect(mainBg.a, closeTo(0.38, 0.02));
      expect(dialogBg.a, closeTo(1.0, 0.001));
      expect(menuBg.a, closeTo(1.0, 0.001));
    });
  });
}
