import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/album_page.dart';
import 'package:poly_music/api.dart' show ApiException;
import 'package:poly_music/src/rust/api/core.dart' show Track;

Track _makeTrack(
  int n, {
  String source = 'youtube',
  String artist = 'Test Artist',
  String? title,
}) =>
    Track(
      source: source,
      id: 'trk_$n',
      title: title ?? 'Track $n',
      artist: artist,
      artwork: 'https://example.com/cover.jpg',
      durationSec: 180.0 + n,
      url: 'http://127.0.0.1:0/t/$source/trk_$n',
    );

AlbumData _makeAlbum(
  String id,
  List<Track> tracks, {
  int? seedIndex,
  String title = 'Test Album',
  String artist = 'Test Artist',
}) =>
    AlbumData(
      id: id,
      source: tracks.first.source,
      title: title,
      artist: artist,
      artwork: 'https://example.com/album_$id.jpg',
      year: 2024,
      tracks: tracks,
      seedIndex: seedIndex,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    clearTrackAlbumCache();
    debugAlbumFetcher = null;
    debugAlbumNowMs = null;
    debugAlbumPrefetchDebounce = null;
    debugBypassPrefetchGuards = false;
  });

  tearDown(() {
    clearTrackAlbumCache();
    debugAlbumFetcher = null;
    debugAlbumNowMs = null;
    debugAlbumPrefetchDebounce = null;
    debugBypassPrefetchGuards = false;
  });

  group('Sibling track caching & 128-entry LRU capacity', () {
    test(
      'caches every sibling track from a fetched album with accurate seedIndex for 0ms hits',
      () async {
        final t0 = _makeTrack(0);
        final t1 = _makeTrack(1);
        final t2 = _makeTrack(2);
        final t3 = _makeTrack(3);
        final album = _makeAlbum('alb-1', [t0, t1, t2, t3], seedIndex: 1);

        var fetchCalls = 0;
        Duration? observedTimeout;
        debugAlbumFetcher = (seed, {required forceRefresh, required timeout}) async {
          fetchCalls++;
          observedTimeout = timeout;
          return album;
        };

        final resolved = await fetchTrackAlbum(t1);
        expect(resolved, isNotNull);
        expect(resolved!.id, 'alb-1');
        expect(resolved.seedIndex, 1);
        expect(fetchCalls, 1);
        expect(observedTimeout, const Duration(seconds: 14));

        // Every sibling track is immediately readable synchronously with exact seedIndex.
        for (var i = 0; i < album.tracks.length; i++) {
          final hit = peekCachedTrackAlbum(album.tracks[i]);
          expect(hit, isNotNull, reason: 'sibling $i should be cached');
          expect(hit!.id, 'alb-1');
          expect(hit.title, 'Test Album');
          expect(hit.tracks.length, 4);
          expect(hit.seedIndex, i);
        }

        // Subsequent fetchTrackAlbum on a sibling track returns from RAM with 0 network calls.
        final sibFetched = await fetchTrackAlbum(t3);
        expect(sibFetched, isNotNull);
        expect(sibFetched!.seedIndex, 3);
        expect(fetchCalls, 1);
      },
    );

    test(
      'caches both requested seed with messy title and canonical sibling tracks, and holds >32 entries',
      () async {
        // Fetch 4 albums x 15 tracks = 60 tracks (> old 32-entry limit, <= new 128-entry limit).
        final albums = <AlbumData>[];
        for (var a = 0; a < 4; a++) {
          final tracks = [
            for (var i = 0; i < 15; i++)
              _makeTrack(a * 100 + i, artist: 'Artist $a'),
          ];
          albums.add(_makeAlbum('alb-$a', tracks, title: 'Album $a', artist: 'Artist $a'));
        }

        debugAlbumFetcher = (seed, {required forceRefresh, required timeout}) async {
          final idx = int.parse(seed.artist.split(' ').last);
          return albums[idx];
        };

        // First album requested with slightly different raw title metadata.
        final messySeed = _makeTrack(
          0,
          artist: 'Artist 0',
          title: 'Track 0 (Official Video)',
        );
        await fetchTrackAlbum(messySeed);
        for (var a = 1; a < 4; a++) {
          await fetchTrackAlbum(albums[a].tracks.first);
        }

        // First album's seed AND siblings must still be in RAM (no premature 32-entry eviction).
        expect(peekCachedTrackAlbum(messySeed)?.id, 'alb-0');
        expect(peekCachedTrackAlbum(albums[0].tracks[14])?.seedIndex, 14);
        expect(peekCachedTrackAlbum(albums[3].tracks[10])?.seedIndex, 10);
      },
    );
  });

  group('Automatic 1-retry on transient errors & non-poisoning cache', () {
    test(
      'retries once automatically after TimeoutException on attempt 1 and succeeds on same call',
      () async {
        final t0 = _makeTrack(10);
        final t1 = _makeTrack(11);
        final album = _makeAlbum('alb-timeout', [t0, t1], seedIndex: 0);

        var attempts = 0;
        debugAlbumFetcher = (seed, {required forceRefresh, required timeout}) async {
          attempts++;
          if (attempts == 1) {
            throw TimeoutException('request timed out', timeout);
          }
          return album;
        };

        final sw = Stopwatch()..start();
        final res = await fetchTrackAlbum(t0);
        sw.stop();

        expect(attempts, 2);
        expect(res, isNotNull);
        expect(res!.id, 'alb-timeout');
        expect(sw.elapsedMilliseconds, greaterThanOrEqualTo(200));
        expect(peekCachedTrackAlbum(t0)?.seedIndex, 0);
        expect(peekCachedTrackAlbum(t1)?.seedIndex, 1);
      },
    );

    test(
      'retries once automatically on network ApiException and 5xx ApiException',
      () async {
        final tNet = _makeTrack(20);
        final albumNet = _makeAlbum('alb-net', [tNet], seedIndex: 0);
        var netAttempts = 0;
        debugAlbumFetcher = (seed, {required forceRefresh, required timeout}) async {
          netAttempts++;
          if (netAttempts == 1) throw ApiException('network');
          return albumNet;
        };
        final resNet = await fetchTrackAlbum(tNet);
        expect(netAttempts, 2);
        expect(resNet?.id, 'alb-net');

        final t503 = _makeTrack(21);
        final album503 = _makeAlbum('alb-503', [t503], seedIndex: 0);
        var s503Attempts = 0;
        debugAlbumFetcher = (seed, {required forceRefresh, required timeout}) async {
          s503Attempts++;
          if (s503Attempts == 1) throw ApiException('http_503');
          return album503;
        };
        final res503 = await fetchTrackAlbum(t503);
        expect(s503Attempts, 2);
        expect(res503?.id, 'alb-503');
      },
    );

    test(
      'does NOT retry on 404 or not_found and caches verified miss for 5s',
      () async {
        var nowMs = 10000;
        debugAlbumNowMs = () => nowMs;

        final t404 = _makeTrack(30);
        var calls = 0;
        debugAlbumFetcher = (seed, {required forceRefresh, required timeout}) async {
          calls++;
          if (calls == 1) throw ApiException('http_404');
          return _makeAlbum('alb-later', [t404], seedIndex: 0);
        };

        expect(await fetchTrackAlbum(t404), isNull);
        expect(calls, 1); // No retry on 404!

        // Cached as null within 5s.
        nowMs += 4000;
        expect(await fetchTrackAlbum(t404), isNull);
        expect(calls, 1);

        // After 5s, miss expires and retries cleanly.
        nowMs += 1000;
        final recovered = await fetchTrackAlbum(t404);
        expect(calls, 2);
        expect(recovered?.id, 'alb-later');
      },
    );

    test(
      'two transient failures do NOT poison _albumMemCache so immediate next call retries cleanly',
      () async {
        var nowMs = 50000;
        debugAlbumNowMs = () => nowMs;

        final track = _makeTrack(40);
        final album = _makeAlbum('alb-recover', [track], seedIndex: 0);
        var attempts = 0;
        debugAlbumFetcher = (seed, {required forceRefresh, required timeout}) async {
          attempts++;
          if (attempts == 1) throw ApiException('network');
          if (attempts == 2) throw TimeoutException('still down');
          return album;
        };

        // First call: attempt 1 + automatic retry attempt 2 -> returns null.
        final first = await fetchTrackAlbum(track);
        expect(first, isNull);
        expect(attempts, 2);

        // Immediate next call (same timestamp, forceRefresh: false) must NOT hit a poisoned null cache.
        final second = await fetchTrackAlbum(track);
        expect(second, isNotNull);
        expect(second!.id, 'alb-recover');
        expect(attempts, 3);
      },
    );

    test(
      'clearTrackAlbumCache cancels a pending retry delay before attempt 2 fires',
      () async {
        final track = _makeTrack(45);
        var attempts = 0;
        final firstStarted = Completer<void>();
        debugAlbumFetcher = (seed, {required forceRefresh, required timeout}) async {
          attempts++;
          if (attempts == 1) {
            firstStarted.complete();
            throw ApiException('network');
          }
          return _makeAlbum('should-not-run', [track], seedIndex: 0);
        };

        final fut = fetchTrackAlbum(track);
        await firstStarted.future;
        // Clear during the 250ms retry backoff window.
        await Future<void>.delayed(const Duration(milliseconds: 50));
        clearTrackAlbumCache();

        final res = await fut;
        expect(res, isNull);
        expect(attempts, 1);
      },
    );
  });

  group('Verified null TTL (5s) and forceRefresh bypass', () {
    test(
      'verified null response is cached for 5s, expires at 5s, and forceRefresh bypasses cache',
      () async {
        var nowMs = 200000;
        debugAlbumNowMs = () => nowMs;

        final track = _makeTrack(50);
        final album = _makeAlbum('alb-fresh', [track], seedIndex: 0);
        var calls = 0;
        AlbumData? nextResponse;

        debugAlbumFetcher = (seed, {required forceRefresh, required timeout}) async {
          calls++;
          return nextResponse;
        };

        // 1. Server returns verified null -> cached for 5s.
        nextResponse = null;
        expect(await fetchTrackAlbum(track), isNull);
        expect(calls, 1);

        // 2. At +4999ms, still served from miss cache (0 new calls).
        nowMs += 4999;
        nextResponse = album;
        expect(await fetchTrackAlbum(track), isNull);
        expect(calls, 1);

        // 3. forceRefresh: true bypasses the 5s null cache immediately!
        final forced = await fetchTrackAlbum(track, forceRefresh: true);
        expect(forced, isNotNull);
        expect(forced!.id, 'alb-fresh');
        expect(calls, 2);

        // 4. forceRefresh: true also bypasses a cached AlbumData hit!
        final updatedAlbum = _makeAlbum(
          'alb-fresh-v2',
          [track],
          seedIndex: 0,
          title: 'Remastered Album',
        );
        nextResponse = updatedAlbum;
        expect((await fetchTrackAlbum(track))?.id, 'alb-fresh');
        expect(calls, 2);
        final forcedHit = await fetchTrackAlbum(track, forceRefresh: true);
        expect(forcedHit?.id, 'alb-fresh-v2');
        expect(calls, 3);

        // 5. Verified null expires automatically after exact 5000ms.
        clearTrackAlbumCache();
        nowMs = 300000;
        calls = 0;
        nextResponse = null;
        expect(await fetchTrackAlbum(track), isNull);
        expect(calls, 1);

        nowMs += 5000;
        nextResponse = album;
        final afterExpiry = await fetchTrackAlbum(track);
        expect(afterExpiry, isNotNull);
        expect(afterExpiry!.id, 'alb-fresh');
        expect(calls, 2);
      },
    );
  });

  group('Proactive prefetchTrackAlbum debounce & in-flight deduplication', () {
    test('is a strict no-op in widget tests when debug bypass is off', () async {
      var calls = 0;
      debugAlbumPrefetchDebounce = const Duration(milliseconds: 20);
      debugAlbumFetcher = (seed, {required forceRefresh, required timeout}) async {
        calls++;
        return _makeAlbum('alb-noop', [seed], seedIndex: 0);
      };

      prefetchTrackAlbum(_makeTrack(60));
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(calls, 0);
    });

    test(
      'debounces rapid skips, skips cached siblings, and shares in-flight request with fetchTrackAlbum',
      () async {
        debugBypassPrefetchGuards = true;
        debugAlbumPrefetchDebounce = const Duration(milliseconds: 40);

        final t0 = _makeTrack(70);
        final t1 = _makeTrack(71);
        final t2 = _makeTrack(72);
        final album = _makeAlbum('alb-prefetch', [t0, t1, t2], seedIndex: 2);

        final requestedIds = <String>[];
        final gate = Completer<AlbumData?>();
        debugAlbumFetcher = (seed, {required forceRefresh, required timeout}) {
          requestedIds.add(seed.id);
          return gate.future;
        };

        // Rapid skips t0 -> t1 -> t2 within debounce window: only t2 should be requested.
        prefetchTrackAlbum(t0);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        prefetchTrackAlbum(t1);
        await Future<void>.delayed(const Duration(milliseconds: 10));
        prefetchTrackAlbum(t2);

        // Wait for debounce to fire and launch the single in-flight request for t2.
        await Future<void>.delayed(const Duration(milliseconds: 70));
        expect(requestedIds, ['trk_72']);

        // User taps t2's title mid-prefetch -> awaits exact same _albumInFlight entry!
        final userTapFuture = fetchTrackAlbum(t2);
        expect(requestedIds, ['trk_72']);

        gate.complete(album);
        final resolved = await userTapFuture;
        expect(resolved?.id, 'alb-prefetch');
        expect(resolved?.seedIndex, 2);

        // Sibling t0 is now cached in RAM -> prefetchTrackAlbum(t0) does zero network calls!
        expect(peekCachedTrackAlbum(t0)?.seedIndex, 0);
        prefetchTrackAlbum(t0);
        await Future<void>.delayed(const Duration(milliseconds: 70));
        expect(requestedIds, ['trk_72']);
      },
    );
  });
}
