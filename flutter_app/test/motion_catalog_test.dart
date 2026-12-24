import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart';
import 'package:http/testing.dart';
import 'package:poly_music/desktop/motion_catalog.dart';
import 'package:poly_music/desktop/music_video.dart';

void main() {
  test('Canvas accepts Cyrillic artist slugs but rejects path separators', () async {
    const id = '1234567890123456789012';
    var slug = 'артист-01';
    var pages = 0;
    final catalog = MotionCatalog(
      client: MockClient((req) async {
        if (req.url.path == '/api/search') {
          return Response.bytes(
            utf8.encode('{"artists":[{"name":"Артист","slug":"$slug"}]}'),
            200,
          );
        }
        pages++;
        expect(req.url.pathSegments, ['artists', 'артист-01']);
        return Response(
          '<div class="artist-page__canvas-container"><source src="https://canvaz.scdn.co/sample.mp4"><a href="spotify:track:$id">',
          200,
        );
      }),
    );
    addTearDown(catalog.close);
    expect(
      await catalog.canvas('АРТИСТ', 'Example', id),
      Uri.parse('https://canvaz.scdn.co/sample.mp4'),
    );
    slug = '../escape';
    expect(await catalog.canvas('Артист', 'Example', id), isNull);
    expect(pages, 1);
  });

  test('matches official clips but rejects wrong versions and artists', () {
    bool match(String title, {String by = 'Артист', int seconds = 203}) =>
        matchesClip(
          {'title': title, 'duration': seconds, 'channel': by},
          'Артист',
          'Песня',
          200,
        );
    expect(match('Артист — Песня (Official Music Video)'), isTrue);
    expect(match('Песня', by: 'Другой'), isFalse);
    expect(match('Песня (Live)'), isFalse);
    expect(match('Песня', seconds: 360), isFalse);
    expect(match('Песня [Official Video]'), isTrue);
  });

  test('restricts Canvas hosts, follows catalog pages and verifies titles', () async {
    const id = '1234567890123456789012';
    String card(String host) =>
        '<div class="artist-page__canvas-container"><source src="https://$host/song.mp4#t=0.1"><a href="spotify:track:$id">';
    final seen = <Uri>[];
    final catalog = MotionCatalog(
      client: MockClient((request) async {
        final uri = request.url;
        seen.add(uri);
        return Response(switch (uri.path) {
          '/api/search' => '{"artists":[{"name":"AB","slug":"ab"}]}',
          '/artists/ab' =>
            '${card("canvaz.scdn.co.fake")}<a href="/artists/ab/2" aria-label="Next">',
          '/artists/ab/2' => card("canvaz.scdn.co"),
          '/oembed' => '{"title":"Song"}',
          _ => throw StateError('unexpected URL'),
        }, 200);
      }),
    );
    addTearDown(catalog.close);
    expect(
      await catalog.canvas('A.B.', 'Song (Official Audio)', 'other'),
      Uri.parse('https://canvaz.scdn.co/song.mp4'),
    );
    expect(seen.map((u) => u.path), [
      '/api/search',
      '/artists/ab',
      '/artists/ab/2',
      '/oembed',
    ]);
    expect(await catalog.canvas('AB', 'Song - Remix', 'other'), isNull);
    expect(await catalog.canvas('Wrong', 'Song', id), isNull);
  });
}
