import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart';
import 'package:http/testing.dart';
import 'package:poly_music/desktop/music_video.dart';

Map _video(
  String id, {
  String type = 'MUSIC_VIDEO_TYPE_OMV',
  String length = '2:40',
}) {
  final watch = {
    'videoId': id,
    'watchEndpointMusicSupportedConfigs': {
      'watchEndpointMusicConfig': {'musicVideoType': type},
    },
  };
  Map column(List<Map> runs) => {
    'musicResponsiveListItemFlexColumnRenderer': {
      'text': {'runs': runs},
    },
  };
  return {
    'musicResponsiveListItemRenderer': {
      'flexColumns': [
        column([
          {
            'text': 'Song',
            'navigationEndpoint': {'watchEndpoint': watch},
          },
        ]),
        column([
          {'text': 'Artist'},
          {'text': length},
        ]),
      ],
    },
  };
}

void main() {
  test('matches official music videos and rejects audio and reactions', () {
    final rows = musicVideoRows([
      _video('AAAAAAAAAAA', type: 'MUSIC_VIDEO_TYPE_ATV'),
      _video('BBBBBBBBBBB', type: 'MUSIC_VIDEO_TYPE_UGC'),
      _video('CCCCCCCCCCC', type: 'MUSIC_VIDEO_TYPE_OFFICIAL_SOURCE_MUSIC'),
      _video('DDDDDDDDDDD', length: '8:42'),
    ]);
    expect(rankClips(rows, 'Artist', 'Song', 142, official: true), [
      'CCCCCCCCCCC',
    ]);
    expect(
      rankClips(
        [
          {
            'id': 'EEEEEEEEEEE',
            'title': 'Artist — Song (Премьера клипа, 2027)',
            'channel': 'Artist',
            'duration': 157,
          },
          {
            'id': 'FFFFFFFFFFF',
            'title': 'Artist — Song (Official Audio)',
            'channel': 'Artist',
            'duration': 142,
          },
          {
            'id': 'GGGGGGGGGGG',
            'title': 'Reaction: Artist — Song (Official Video)',
            'channel': 'Other',
            'duration': 142,
          },
        ],
        'Artist',
        'Song',
        142,
      ),
      ['EEEEEEEEEEE'],
    );
  });

  test(
    'motion compares decoded pixels and treats missing frames separately',
    () {
      final a = Uint8List(32 * 18 * 4);
      final b = Uint8List.fromList(List.filled(a.length, 200));
      expect(compareFrames([a, a, a]), ClipMotion.still);
      expect(compareFrames([a, b, a]), ClipMotion.moving);
      expect(compareFrames([a]), ClipMotion.unknown);
    },
  );

  test(
    'prefers moving video and reuses local file without a second lookup',
    () async {
      final dir = await Directory.systemTemp.createTemp('clips-test');
      addTearDown(() => dir.delete(recursive: true));
      var calls = 0;
      final catalog = MusicVideoCatalog(
        directory: dir,
        client: MockClient((request) async {
          calls++;
          expect(request.url.host, 'music.youtube.com');
          return Response(
            jsonEncode({
              'contents': [
                _video('AAAAAAAAAAA', length: '2:22'),
                _video('BBBBBBBBBBB'),
                _video('CCCCCCCCCCC'),
              ],
            }),
            200,
          );
        }),
        preview: (id) async => switch (id) {
          'AAAAAAAAAAA' => ClipMotion.still,
          'BBBBBBBBBBB' => ClipMotion.unknown,
          _ => ClipMotion.moving,
        },
      );
      addTearDown(catalog.close);
      final id = await catalog.find('Artist', 'Song', 142);
      expect(id, 'CCCCCCCCCCC');
      final file = await File('${dir.path}/$id.mp4').writeAsBytes([1, 2, 3]);
      expect(await catalog.find('Artist', 'Song', 142), id);
      expect(await catalog.prepare(id!), file.uri);
      expect(calls, 1);
      await expectLater(catalog.prepare('../escape'), throwsFormatException);
    },
  );

  test('a failed download is never published in cache', () async {
    final dir = await Directory.systemTemp.createTemp('clips-failure');
    addTearDown(() => dir.delete(recursive: true));
    final tool = await File('${dir.path}/test-tool')
        .writeAsString('#!/bin/sh\necho "Sign in to confirm" >&2\nexit 1\n');
    await Process.run('chmod', ['+x', tool.path]);
    final catalog = MusicVideoCatalog(directory: dir, tool: tool.path);
    addTearDown(catalog.close);
    await expectLater(
      catalog.prepare('AAAAAAAAAAA'),
      throwsA(isA<ClipSignInRequired>()),
    );
    expect(await dir.list().toList(), hasLength(1));
  }, skip: Platform.isWindows);
}
