import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' show MockClient;
import 'package:poly_music/api.dart';
import 'package:poly_music/art.dart';
import 'package:poly_music/desktop/win_platform_service.dart';
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/web_core.dart';

class _StreamingMockClient extends http.BaseClient {
  _StreamingMockClient(this._handler);

  final Future<http.StreamedResponse> Function(http.BaseRequest req) _handler;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _handler(request);
}

void main() {
  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
  });

  tearDown(() async {
    debugAllowedFileRootsOverride = null;
    debugArtHttpClientOverride = null;
    Api.instance.debugSecureRead = (_) async => null;
    Api.instance.debugSecureWrite = (_, _) async {};
    Api.instance.debugSecureDelete = (_) async {};
    await Api.instance.clearSession();
    Api.resetHttpClient();
  });

  group('art.dart URL sanitization & SSRF/file:// protection', () {
    test('sanitizeRemoteArtUrl allows CDN/origin HTTPS and rejects unsafe URLs', () {
      expect(
        sanitizeRemoteArtUrl('/avatars/user1.jpg?size=192'),
        'https://music.polyhrome.online/avatars/user1.jpg?size=192',
      );
      expect(
        sanitizeRemoteArtUrl('https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg'),
        'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg',
      );
      expect(
        sanitizeRemoteArtUrl('https://i.scdn.co/image/ab67616d0000b273'),
        'https://image-cdn-ak.spotifycdn.com/image/ab67616d0000b273',
      );
      expect(
        sanitizeRemoteArtUrl('https://i1.sndcdn.com/artworks-123-t500x500.jpg'),
        'https://i1.sndcdn.com/artworks-123-t500x500.jpg',
      );
      expect(
        sanitizeRemoteArtUrl('https://e-cdns-images.dzcdn.net/images/cover/abc.jpg'),
        'https://e-cdns-images.dzcdn.net/images/cover/abc.jpg',
      );

      // Rejected schemes, hosts, IPs, ports, credentials, traversals
      for (final bad in const [
        '',
        '   ',
        'file:///etc/passwd',
        'file:///dev/zero',
        'file://attacker/share/x.png',
        'http://i.ytimg.com/vi/abc/hqdefault.jpg',
        'https://127.0.0.1/a.png',
        'https://127.1/a.png',
        'https://0x7f.0.0.1/a.png',
        'https://[::1]/a.png',
        'https://169.254.169.254/latest/meta-data/',
        'https://localhost/a.png',
        'https://evil.example/tracker.png',
        'https://ytimg.com.evil.example/a.png',
        'https://user:pass@i.ytimg.com/a.jpg',
        'https://music.polyhrome.online:8443/avatars/a.jpg',
        '//evil.example/a.png',
        '/avatars/../secret.png',
        'javascript:alert(1)',
      ]) {
        expect(sanitizeRemoteArtUrl(bad), isNull, reason: 'must reject $bad');
      }
    });

    test('file:// rejects remote UNC host, outside-root paths, and oversized files', () async {
      final allowedRoot = await Directory.systemTemp.createTemp('poly_art_allow_');
      final outsideRoot = await Directory.systemTemp.createTemp('poly_art_out_');
      addTearDown(() async {
        await allowedRoot.delete(recursive: true);
        await outsideRoot.delete(recursive: true);
      });
      debugAllowedFileRootsOverride = [allowedRoot.path];

      // 1. Remote SMB/UNC URI must be blocked before touching FS.
      await expectLater(
        () => debugLoadArtBytes('file://attacker/share/ntlm.png'),
        throwsA(isA<FileSystemException>()),
      );

      // 2. File outside allowed app directories must be blocked.
      final secretFile = File('${outsideRoot.path}${Platform.pathSeparator}secret.png');
      await secretFile.writeAsBytes([1, 2, 3, 4]);
      await expectLater(
        () => debugLoadArtBytes(Uri.file(secretFile.path).toString()),
        throwsA(isA<FileSystemException>()),
      );

      // 3. Regular small file inside allowed directory succeeds.
      final goodFile = File('${allowedRoot.path}${Platform.pathSeparator}cover.png');
      await goodFile.writeAsBytes([0x89, 0x50, 0x4E, 0x47]);
      final got = await debugLoadArtBytes(Uri.file(goodFile.path).toString());
      expect(got, Uint8List.fromList([0x89, 0x50, 0x4E, 0x47]));

      // 4. Oversized (> 15 MB) file inside allowed dir is rejected before readAsBytes.
      final bigFile = File('${allowedRoot.path}${Platform.pathSeparator}huge.bin');
      final raf = await bigFile.open(mode: FileMode.write);
      try {
        await raf.truncate(15 * 1024 * 1024 + 1024);
      } finally {
        await raf.close();
      }
      await expectLater(
        () => debugLoadArtBytes(Uri.file(bigFile.path).toString()),
        throwsA(isA<FileSystemException>()),
      );
    });

    test('remote artwork blocks SSRF redirects and enforces 10 MB streaming cap', () async {
      var httpCalls = 0;
      debugArtHttpClientOverride = _StreamingMockClient((req) async {
        httpCalls++;
        if (req.url.path.contains('redirect_evil')) {
          return http.StreamedResponse(
            const Stream<List<int>>.empty(),
            302,
            headers: {'location': 'http://127.0.0.1:8080/internal'},
          );
        }
        if (req.url.path.contains('too_big_stream')) {
          // Stream 11 MB in 1 MB chunks without Content-Length header.
          final chunk = Uint8List(1024 * 1024);
          return http.StreamedResponse(
            Stream<List<int>>.fromIterable(List.filled(11, chunk)),
            200,
          );
        }
        return http.StreamedResponse(
          Stream<List<int>>.value([1, 2, 3, 4]),
          200,
          contentLength: 4,
        );
      });

      // Disallowed host must never trigger an HTTP request.
      await expectLater(
        () => debugLoadArtBytes('https://evil.example/cover.jpg'),
        throwsException,
      );
      expect(httpCalls, 0);

      // Allowed host redirecting to loopback must be blocked.
      await expectLater(
        () => debugLoadArtBytes('https://i1.sndcdn.com/redirect_evil.jpg'),
        throwsException,
      );
      expect(httpCalls, 1);

      // Allowed host streaming > 10 MB must abort cleanly.
      await expectLater(
        () => debugLoadArtBytes('https://i1.sndcdn.com/too_big_stream.jpg'),
        throwsException,
      );

      // Valid small cover succeeds.
      final ok = await debugLoadArtBytes('https://i1.sndcdn.com/good.jpg');
      expect(ok, Uint8List.fromList([1, 2, 3, 4]));
    });
  });

  group('Api, deep-link & WebRustCore security hardening', () {
    test('Api.isValidTelegramAuthUrl restricts to https t.me / telegram.me', () {
      expect(Api.isValidTelegramAuthUrl('https://t.me/Poly_Music_UPD_bot?start=abc'), isTrue);
      expect(Api.isValidTelegramAuthUrl('https://telegram.me/Poly_Music_UPD_bot'), isTrue);
      expect(Api.isValidTelegramAuthUrl('http://t.me/Poly_Music_UPD_bot'), isFalse);
      expect(Api.isValidTelegramAuthUrl('file:///C:/Windows/System32/calc.exe'), isFalse);
      expect(Api.isValidTelegramAuthUrl('https://t.me.evil.com/bot'), isFalse);
      expect(Api.isValidTelegramAuthUrl('https://t.me:8443/bot'), isFalse);
      expect(Api.isValidTelegramAuthUrl('javascript:alert(1)'), isFalse);
    });

    test('Api.restore keeps valid session token when cached user JSON is corrupt', () async {
      final storage = <String, String>{
        'poly_session_v1': 'valid_tok_xyz',
        'poly_session_v1.user': '{not valid json!!!',
      };
      Api.instance.debugSecureRead = (k) async => storage[k];
      Api.instance.debugSecureWrite = (k, v) async => storage[k] = v;
      Api.instance.debugSecureDelete = (k) async => storage.remove(k);
      Api.setHttpClientForTest(
        MockClient((req) async => http.Response('{"error":"offline"}', 503)),
      );

      final restored = await Api.instance.restore();
      expect(restored, isTrue);
      expect(Api.instance.signedIn, isTrue);
      expect(Api.instance.token, 'valid_tok_xyz');
    });

    test('Api.sharePlaylist filters out local tracks and non-HTTPS artwork', () async {
      final storage = <String, String>{};
      Api.instance.debugSecureRead = (k) async => storage[k];
      Api.instance.debugSecureWrite = (k, v) async => storage[k] = v;
      Api.instance.debugSecureDelete = (k) async => storage.remove(k);
      await Api.instance.debugSaveSession('tok_share', {'id': 5, 'username': 'u'});

      late Map<String, dynamic> sentBody;
      Api.setHttpClientForTest(
        MockClient((req) async {
          sentBody = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({'url': 'https://music.polyhrome.online/p/abc'}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );

      await Api.instance.sharePlaylist('pl1', 'Mix', [
        const Track(
          source: 'local',
          id: r'C:\Users\Alice\Music\secret.mp3',
          title: 'Private',
          artist: 'Alice',
          artwork: 'file:///C:/Users/Alice/art.jpg',
          durationSec: 120,
          url: '',
        ),
        const Track(
          source: 'spotify',
          id: '4jvjzW7Hm0yK4LvvE0Paz9',
          title: 'Public',
          artist: 'Artist',
          artwork: 'file:///local/cover.jpg',
          durationSec: 180,
          url: '',
        ),
        const Track(
          source: 'youtube',
          id: 'dQw4w9WgXcQ',
          title: 'Public 2',
          artist: 'Artist',
          artwork: 'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg',
          durationSec: 213,
          url: '',
        ),
      ]);

      final sentTracks = sentBody['tracks'] as List;
      expect(sentTracks.length, 2);
      expect(sentTracks.any((t) => (t as Map)['source'] == 'local'), isFalse);
      expect((sentTracks[0] as Map)['artwork'], isNull);
      expect(
        (sentTracks[1] as Map)['artwork'],
        'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg',
      );
    });

    test('WinPlatformService.parseDeepLink rejects cleartext http:// URLs', () {
      expect(
        WinPlatformService.parseDeepLink('https://music.polyhrome.online/p/code123'),
        isNotNull,
      );
      expect(
        WinPlatformService.parseDeepLink('polymusic://p/code123'),
        isNotNull,
      );
      expect(
        WinPlatformService.parseDeepLink('http://music.polyhrome.online/p/code123'),
        isNull,
      );
    });

    test('WebRustCore.crateApiCoreTrackFromLink validates source, id, and artwork CDN', () async {
      final web = WebRustCore();
      final good = await web.crateApiCoreTrackFromLink(
        source: 'spotify',
        id: '4jvjzW7Hm0yK4LvvE0Paz9',
        title: 'Star\nShopping',
        artist: 'Lil Peep',
        artwork: 'https://evil.example/pixel.png',
      );
      expect(good.title, 'StarShopping');
      expect(good.artwork, isNull);

      final goodArt = await web.crateApiCoreTrackFromLink(
        source: 'youtube',
        id: 'dQw4w9WgXcQ',
        title: 'Rick',
        artist: 'Astley',
        artwork: 'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg',
      );
      expect(
        goodArt.artwork,
        'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg',
      );

      await expectLater(
        () => web.crateApiCoreTrackFromLink(
          source: 'local',
          id: '/etc/passwd',
          title: 'Bad',
          artist: 'Bad',
        ),
        throwsArgumentError,
      );
      await expectLater(
        () => web.crateApiCoreTrackFromLink(
          source: 'soundcloud',
          id: 'https://evil.example/track',
          title: 'Bad',
          artist: 'Bad',
        ),
        throwsArgumentError,
      );
    });
  });
}
