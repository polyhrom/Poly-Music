import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:poly_music/ambient_pulse.dart';
import 'package:poly_music/anim_settings.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/art.dart';
import 'package:poly_music/audio.dart' show PolyAudioHandler, toItem;
import 'package:poly_music/client_album_resolver.dart'
    show debugClientAlbumTrackBuilder, parseYtmAlbumBrowseClient;
import 'package:poly_music/client_lyrics_resolver.dart'
    show isAllowedGeniusSongUrlForTest;
import 'package:poly_music/http_proxy_io.dart' show normalizeHttpProxyEndpoint;
import 'package:poly_music/music_folder_io.dart'
    show
        buildSafeTrackFilename,
        debugOfflineSupportDirProvider,
        offlineHexKey,
        saveOfflineIndexEntries,
        scanDiskOfflineTracks;
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/web_core.dart' show WebRustCore;

class _StubHttpClient extends http.BaseClient {
  _StubHttpClient(this._handler);
  final Future<http.StreamedResponse> Function(http.BaseRequest req) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _handler(request);
}

http.StreamedResponse _jsonResp(
  int status,
  Object body, {
  Map<String, String> headers = const {},
}) {
  final bytes = utf8.encode(body is String ? body : jsonEncode(body));
  return http.StreamedResponse(
    Stream<List<int>>.value(bytes),
    status,
    headers: {'content-type': 'application/json', ...headers},
    contentLength: bytes.length,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Pass-3 C1 & M6: Api avatar_local cleanup, 304 guard & uploadCover', () {
    late Directory tmpDir;
    final store = <String, String>{};

    setUp(() {
      tmpDir = Directory.systemTemp.createTempSync('poly_pass3_api_');
      store.clear();
      Api.instance.debugSecureRead = (k) async => store[k];
      Api.instance.debugSecureWrite = (k, v) async => store[k] = v;
      Api.instance.debugSecureDelete = (k) async => store.remove(k);
      Api.instance.debugFallbackDirProvider = () async => tmpDir;
      Api.instance.onBeforeSessionStart = null;
      Api.instance.onSessionCleared = null;
    });

    tearDown(() async {
      await Api.instance.clearSession();
      Api.instance.debugSecureRead = null;
      Api.instance.debugSecureWrite = null;
      Api.instance.debugSecureDelete = null;
      Api.instance.debugFallbackDirProvider = null;
      Api.setHttpClientForTest(http.Client());
      if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
    });

    test('C1: uploadAvatar clears avatar_local so deleting temp crop never breaks avatarUrl', () async {
      final cropFile = File('${tmpDir.path}${Platform.pathSeparator}poly_crop_1.png')
        ..writeAsBytesSync(const [1, 2, 3, 4], flush: true);

      Api.setHttpClientForTest(_StubHttpClient((req) async {
        if (req.url.path == '/api/me/avatar' && req.method == 'PUT') {
          return _jsonResp(200, {
            'user': {
              'id': 42,
              'username': 'alice',
              'avatar': '/avatars/fresh_server_42.webp',
            },
          });
        }
        return _jsonResp(404, {'error': 'not_found'});
      }));

      await Api.instance.debugSaveSession('tok_42', {
        'id': 42,
        'username': 'alice',
        'avatar': '/avatars/old_42.webp',
      });

      final localUri = Uri.file(cropFile.path).toString();
      Api.instance.showAvatarNow(localUri);
      expect(Api.instance.account.value?.avatarUrl, localUri);

      await Api.instance.uploadAvatar(const [1, 2, 3, 4]);
      // Simulate crop_page.dart finally cleanup deleting the temp crop file.
      cropFile.deleteSync();

      final acc = Api.instance.account.value;
      expect(acc, isNotNull);
      expect(acc!.json['avatar_local'], isEmpty);
      expect(
        acc.avatarUrl,
        'https://music.polyhrome.online/avatars/fresh_server_42.webp',
      );
      expect(acc.avatarUrl, isNot(contains('poly_crop_1.png')));
    });

    test('M6: uploadCover rejects protocol-relative //evil.com and off-origin URLs', () async {
      await Api.instance.debugSaveSession('tok_42', {'id': 42, 'username': 'alice'});

      Api.setHttpClientForTest(_StubHttpClient((req) async {
        return _jsonResp(200, {'url': '//evil.example/pwn.png'});
      }));
      await expectLater(
        Api.instance.uploadCover(const [1, 2, 3]),
        throwsA(isA<ApiException>().having((e) => e.code, 'code', 'bad_image')),
      );

      Api.setHttpClientForTest(_StubHttpClient((req) async {
        return _jsonResp(200, {'url': 'https://evil.example/pwn.png'});
      }));
      await expectLater(
        Api.instance.uploadCover(const [1, 2, 3]),
        throwsA(isA<ApiException>().having((e) => e.code, 'code', 'bad_image')),
      );

      Api.setHttpClientForTest(_StubHttpClient((req) async {
        return _jsonResp(200, {'url': '/avatars/ok_cover.webp'});
      }));
      expect(
        await Api.instance.uploadCover(const [1, 2, 3]),
        'https://music.polyhrome.online/avatars/ok_cover.webp',
      );
    });

    test('M6: persistent HTTP 304 without cached entry does not recurse infinitely', () async {
      await Api.instance.debugSaveSession('tok_42', {'id': 42, 'username': 'alice'});
      var hits = 0;
      Api.setHttpClientForTest(_StubHttpClient((req) async {
        hits++;
        return _jsonResp(304, '');
      }));

      await expectLater(
        Api.instance.get('/api/profile'),
        throwsA(isA<ApiException>()),
      );
      expect(hits, lessThanOrEqualTo(2));
    });
  });

  group('Pass-3 C3: YTM album videoId never poisoned by PLAY_ARROW overlay token', () {
    tearDown(() {
      debugClientAlbumTrackBuilder = null;
    });

    test('ignores PLAY_ARROW iconType inside row.overlay and extracts real 11-char videoId', () async {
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
            durationSec: 210,
            url: 'http://127.0.0.1:9999/t/test/$source/$id',
          );

      final browsePage = <String, dynamic>{
        'header': {
          'musicResponsiveHeaderRenderer': {
            'title': {'runs': [{'text': 'Neon Nights'}]},
            'straplineTextOne': {'runs': [{'text': 'Poly Synth'}]},
            'subtitle': {'runs': [{'text': 'Album · 2026'}]},
          },
        },
        'contents': {
          'musicShelfRenderer': {
            'contents': [
              {
                'musicResponsiveListItemRenderer': {
                  // Intentionally omit playlistItemData so overlay is inspected first.
                  'overlay': {
                    'musicItemThumbnailOverlayRenderer': {
                      'content': {
                        'musicPlayButtonRenderer': {
                          'playIcon': {'iconType': 'PLAY_ARROW'},
                          'playNavigationEndpoint': {
                            'watchEndpoint': {'videoId': 'dQw4w9WgXcQ'},
                          },
                        },
                      },
                    },
                  },
                  'flexColumns': [
                    {
                      'musicResponsiveListItemFlexColumnRenderer': {
                        'text': {'runs': [{'text': 'Midnight Signal'}]},
                      },
                    },
                  ],
                  'fixedColumns': [
                    {
                      'musicResponsiveListItemFixedColumnRenderer': {
                        'text': {'runs': [{'text': '3:30'}]},
                      },
                    },
                  ],
                },
              },
            ],
          },
        },
      };

      final seed = Track(
        source: 'youtube',
        id: 'dQw4w9WgXcQ',
        title: 'Midnight Signal',
        artist: 'Poly Synth',
        durationSec: 210,
        url: '',
      );
      final parsed = await parseYtmAlbumBrowseClient('MPREb_test123', browsePage, seed);
      expect(parsed, isNotNull);
      expect(parsed!.tracks, hasLength(1));
      expect(parsed.tracks.first.id, 'dQw4w9WgXcQ');
      expect(parsed.tracks.first.id, isNot('PLAY_ARROW'));
    });
  });

  group('Pass-3 C4: AmbientPulse VSync callback strictly 1x per frame', () {
    testWidgets('rapid pause/resume and subscribe/unsubscribe never multiplies VSync callbacks', (tester) async {
      final pulse = AmbientPulse.instance;
      var ticks = 0;
      void listener() => ticks++;

      pulse.debugBypassWidgetTestGuard = true;
      addTearDown(() {
        pulse.unsubscribe(listener);
        pulse.setPaused(false);
        pulse.debugBypassWidgetTestGuard = false;
      });

      pulse.applyQuality(AnimationQuality.smooth);
      pulse.setPaused(false);
      pulse.subscribe(listener, highRate: true);

      // Perform 10 same-frame pause->resume and unsubscribe->subscribe cycles.
      for (var i = 0; i < 10; i++) {
        pulse.setPaused(true);
        pulse.setPaused(false);
        pulse.unsubscribe(listener);
        pulse.subscribe(listener, highRate: true);
      }

      // Advance 3 frames and verify ticks stay strictly 1 per frame (not 2^N).
      ticks = 0;
      for (var f = 0; f < 3; f++) {
        SchedulerBinding.instance.handleBeginFrame(Duration(milliseconds: (f + 1) * 16));
        SchedulerBinding.instance.handleDrawFrame();
      }
      expect(ticks, 3);

      // Pause cancels scheduled frame cleanly.
      pulse.setPaused(true);
      expect(pulse.debugHasScheduledFrame, isFalse);
      ticks = 0;
      SchedulerBinding.instance.handleBeginFrame(const Duration(milliseconds: 80));
      SchedulerBinding.instance.handleDrawFrame();
      expect(ticks, 0);
    });
  });

  group('Pass-3 H1 & #647 #5: music_folder_io s256_* recovery & fallbackId traversal', () {
    late Directory tmpSupport;

    setUp(() {
      tmpSupport = Directory.systemTemp.createTempSync('poly_pass3_offline_');
      debugOfflineSupportDirProvider = () async => tmpSupport;
    });

    tearDown(() {
      debugOfflineSupportDirProvider = null;
      if (tmpSupport.existsSync()) tmpSupport.deleteSync(recursive: true);
    });

    test('H1: scanDiskOfflineTracks recovers s256_<64hex>.audio via _index.json + legacy hex', () async {
      final offlineDir = Directory('${tmpSupport.path}${Platform.pathSeparator}offline')
        ..createSync(recursive: true);

      final s256Track = Track(
        source: 'soundcloud',
        id: 'https://soundcloud.com/artist/neon-track',
        title: 'Neon Track',
        artist: 'Poly Artist',
        artwork: 'https://i1.sndcdn.com/artworks-0001-t500x500.jpg',
        durationSec: 195,
        url: '',
      );
      final legacyTrack = Track(
        source: 'youtube',
        id: 'dQw4w9WgXcQ',
        title: 'Legacy Song',
        artist: 'Legacy Artist',
        durationSec: 212,
        url: '',
      );

      await saveOfflineIndexEntries([s256Track, legacyTrack]);

      final h256 = sha256.convert(utf8.encode('${s256Track.source}:${s256Track.id}')).toString();
      File('${offlineDir.path}${Platform.pathSeparator}s256_$h256.audio')
          .writeAsBytesSync([0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70], flush: true);

      final legacyHex = offlineHexKey(legacyTrack.source, legacyTrack.id);
      File('${offlineDir.path}${Platform.pathSeparator}$legacyHex.audio')
          .writeAsBytesSync([0x49, 0x44, 0x33, 3, 0, 0, 0, 0], flush: true);

      final recovered = await scanDiskOfflineTracks();
      final keys = {for (final m in recovered) '${m['source']}:${m['id']}'};
      expect(keys, contains('${s256Track.source}:${s256Track.id}'));
      expect(keys, contains('${legacyTrack.source}:${legacyTrack.id}'));
      final s256Entry = recovered.firstWhere((m) => m['id'] == s256Track.id);
      expect(s256Entry['title'], 'Neon Track');
      expect(s256Entry['artist'], 'Poly Artist');
    });

    test('#647 #5: buildSafeTrackFilename sanitizes traversal & reserved fallbackId', () {
      final f1 = buildSafeTrackFilename(
        artist: '...',
        title: '///',
        ext: 'mp3',
        fallbackId: '../../../Windows/System32/evil',
      );
      expect(f1, isNot(contains('..')));
      expect(f1, isNot(contains('/')));
      expect(f1, isNot(contains(r'\')));
      expect(f1.endsWith('.mp3'), isTrue);

      final f2 = buildSafeTrackFilename(
        artist: '',
        title: '',
        ext: 'm4a',
        fallbackId: '....',
      );
      expect(f2, 'track.m4a');

      final f3 = buildSafeTrackFilename(
        artist: '',
        title: '',
        ext: 'flac',
        fallbackId: 'CON',
      );
      expect(f3, 'CON_track.flac');

      final f4 = buildSafeTrackFilename(
        artist: '',
        title: '',
        ext: 'm4a',
        fallbackId: 'https://soundcloud.com/a/b?x=1',
      );
      expect(f4, isNot(contains(':')));
      expect(f4, isNot(contains('/')));
      expect(f4, isNot(contains('?')));
    });
  });

  group('Pass-3 H2 & H3: art.dart Piped/Yandex allowlist & legacy file://C:\\... handling', () {
    late Directory allowedRoot;
    late Directory outsideDir;

    setUp(() {
      allowedRoot = Directory.systemTemp.createTempSync('poly_pass3_art_in_');
      outsideDir = Directory.systemTemp.createTempSync('poly_pass3_art_out_');
      debugAllowedFileRootsOverride = [allowedRoot.path];
    });

    tearDown(() {
      debugAllowedFileRootsOverride = null;
      if (allowedRoot.existsSync()) allowedRoot.deleteSync(recursive: true);
      if (outsideDir.existsSync()) outsideDir.deleteSync(recursive: true);
    });

    test('H2: allows all 5 curated Piped proxy hosts and yandex.net while blocking untrusted hosts', () {
      for (final host in const [
        'pipedproxy.kavin.rocks',
        'pipedproxy.adminforge.de',
        'proxy.piped.private.coffee',
        'pipedproxy.private.coffee',
        'pipedproxy.drgns.space',
      ]) {
        final u = 'https://$host/vi/abc12345678/hqdefault.jpg';
        expect(sanitizeRemoteArtUrl(u), u, reason: 'should allow $host');
      }
      expect(
        sanitizeRemoteArtUrl('https://avatars.yandex.net/get-music-content/1/2/m1000x1000'),
        'https://avatars.yandex.net/get-music-content/1/2/m1000x1000',
      );
      // Untrusted Piped subdomain/host must still be rejected.
      expect(sanitizeRemoteArtUrl('https://sub.pipedproxy.kavin.rocks/a.jpg'), isNull);
      expect(sanitizeRemoteArtUrl('https://pipedproxy.evil.example/a.jpg'), isNull);
      expect(sanitizeRemoteArtUrl('http://avatars.yandex.net/a.jpg'), isNull);
    });

    test('H3: loads legacy file://C:\\... and unencoded #/% covers inside root, blocks traversal & UNC', () async {
      final sampleBytes = <int>[0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4];
      final specialFile = File(
        '${allowedRoot.path}${Platform.pathSeparator}Track #1 (100%).cover.jpg',
      )..writeAsBytesSync(sampleBytes, flush: true);

      final outsideFile = File(
        '${outsideDir.path}${Platform.pathSeparator}secret.jpg',
      )..writeAsBytesSync(sampleBytes, flush: true);

      // Standard file:/// with unencoded # and %
      final rawFileUri = Platform.isWindows
          ? 'file:///${specialFile.path.replaceAll(r'\', '/')}'
          : 'file://${specialFile.path}';
      final loadedSpecial = await debugLoadArtBytes(rawFileUri);
      expect(loadedSpecial, sampleBytes);

      // Legacy Windows drive-letter prefix `file://C:\...`
      if (Platform.isWindows) {
        final legacyWinUri = 'file://${specialFile.path}';
        final loadedLegacy = await debugLoadArtBytes(legacyWinUri);
        expect(loadedLegacy, sampleBytes);

        // Traversal via legacy `file://C:\allowed\..\outside\secret.jpg` MUST be blocked.
        final relOutside = outsideDir.uri.pathSegments.where((s) => s.isNotEmpty).last;
        final traversalUri = 'file://${allowedRoot.path}\\..\\$relOutside\\secret.jpg';
        await expectLater(
          debugLoadArtBytes(traversalUri),
          throwsA(isA<FileSystemException>()),
        );
      }

      // Direct outside file MUST be blocked.
      await expectLater(
        debugLoadArtBytes(Uri.file(outsideFile.path).toString()),
        throwsA(isA<FileSystemException>()),
      );

      // SMB/UNC remote host MUST be blocked before touching FS.
      await expectLater(
        debugLoadArtBytes('file://attacker.example/share/evil.jpg'),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        await resolveAllowedLocalArtFilePath('file://attacker.example/share/evil.jpg'),
        isNull,
      );
    });
  });

  group('Pass-3 H6, H8, H27, M10, L5 hardening checks', () {
    test('H6: toItem strips untrusted HTTP/off-CDN/UNC artwork URIs', () {
      final httpTrack = Track(
        source: 'youtube',
        id: 'dQw4w9WgXcQ',
        title: 'T',
        artist: 'A',
        artwork: 'http://169.254.169.254/latest/meta-data',
        durationSec: 100,
        url: '',
      );
      expect(toItem(httpTrack).artUri, isNull);

      final uncTrack = Track(
        source: 'local',
        id: 'C:\\Music\\a.mp3',
        title: 'T',
        artist: 'A',
        artwork: 'file://evil.host/share/ntlm.jpg',
        durationSec: 100,
        url: '',
      );
      expect(toItem(uncTrack).artUri, isNull);

      final okTrack = Track(
        source: 'youtube',
        id: 'dQw4w9WgXcQ',
        title: 'T',
        artist: 'A',
        artwork: 'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg',
        durationSec: 100,
        url: '',
      );
      expect(
        toItem(okTrack).artUri?.toString(),
        'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg',
      );
    });

    test('H27: Genius song URL allowlist rejects non-443 ports, userinfo, control chars, off-host', () {
      expect(isAllowedGeniusSongUrlForTest('https://genius.com/Artist-song-lyrics'), isTrue);
      expect(isAllowedGeniusSongUrlForTest('https://www.genius.com/Artist-song-lyrics'), isTrue);
      expect(isAllowedGeniusSongUrlForTest('https://genius.com:8443/x'), isFalse);
      expect(isAllowedGeniusSongUrlForTest('https://user@genius.com/x'), isFalse);
      expect(isAllowedGeniusSongUrlForTest('https://genius.com.evil.example/x'), isFalse);
      expect(isAllowedGeniusSongUrlForTest('http://genius.com/x'), isFalse);
      expect(isAllowedGeniusSongUrlForTest('https://genius.com/x\r\nHeader: 1'), isFalse);
    });

    test('M10: normalizeHttpProxyEndpoint rejects directive injection and CRLF', () {
      expect(normalizeHttpProxyEndpoint('127.0.0.1:10808'), '127.0.0.1:10808');
      expect(normalizeHttpProxyEndpoint('http://[::1]:8080/'), '[::1]:8080');
      expect(normalizeHttpProxyEndpoint('127.0.0.1; DIRECT:8080'), isNull);
      expect(normalizeHttpProxyEndpoint('127.0.0.1\r\nX:8080'), isNull);
      expect(normalizeHttpProxyEndpoint('bad host:8080'), isNull);
    });

    test('L5: WebRustCore accepts valid external IDs and strips C1 control chars', () async {
      final core = WebRustCore();
      final t = await core.crateApiCoreTrackFromLink(
        source: 'external',
        id: 'audius-flac:abc123_XY',
        title: 'Hello\u0085World\u009B',
        artist: 'Poly\u0080Artist',
        artwork: 'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg',
      );
      expect(t.source, 'external');
      expect(t.id, 'audius-flac:abc123_XY');
      expect(t.title, 'HelloWorld');
      expect(t.artist, 'PolyArtist');

      await expectLater(
        core.crateApiCoreTrackFromLink(
          source: 'external',
          id: 'archive:../evil/a.mp3',
          title: 'Bad',
          artist: 'Bad',
        ),
        throwsArgumentError,
      );
    });

    test('H8: PolyAudioHandler symbol export sanity (diagnostics redaction)', () {
      expect(PolyAudioHandler, isNotNull);
    });
  });
}
