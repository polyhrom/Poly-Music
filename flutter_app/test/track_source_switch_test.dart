import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/artist_page.dart' show showTrackMenu;
import 'package:poly_music/audio.dart'
    show
        PolyAudioHandler,
        TrackSourceOverride,
        TrackSourceReplaceResult,
        decodeTrackSourceOverridesJson,
        encodeTrackSourceOverridesJson,
        putTrackSourceOverride,
        replaceMatchingTracksInList,
        resolveTrackSourceOverrideFromMap,
        trackSourceKey,
        trackSourceOverridesSettingKey;
import 'package:poly_music/i18n.dart' show appLang;
import 'package:poly_music/library_page.dart' show playlistsVersion;
import 'package:poly_music/main.dart' as app_main;
import 'package:poly_music/player_extras.dart' show favoritesVersion;
import 'package:poly_music/search_source_preset.dart'
    show
        debugIsSignedInOverride,
        debugServerSearchOverride,
        resetSearchSourcePresetForTest;
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/src/rust/api/library.dart'
    show
        PlaylistInfo,
        favorites,
        getSetting,
        likeTracks,
        playlists,
        reorderFavorites,
        setSetting;
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/track_source_switch.dart';
import 'package:poly_music/web_core.dart';

class _FakeSourceSwitchCore extends WebRustCore {
  Map<String, List<Track>> resultsBySource = {};
  Set<String> failingSources = {};
  final List<(String query, String source)> searchCalls = [];

  final Map<String, String> settings = {};
  final List<Track> rawFavorites = [];
  final List<PlaylistInfo> storedPlaylists = [];
  final List<(String source, String id)> trackFromLinkCalls = [];

  void resetState() {
    resultsBySource = {};
    failingSources = {};
    searchCalls.clear();
    settings.clear();
    rawFavorites.clear();
    storedPlaylists.clear();
    trackFromLinkCalls.clear();
  }

  @override
  Future<List<Track>> crateApiCoreSearchIn({
    required String query,
    required String source,
  }) async {
    searchCalls.add((query, source));
    if (failingSources.contains(source)) {
      throw Exception('down: $source');
    }
    return resultsBySource[source] ?? const <Track>[];
  }

  @override
  Future<Track> crateApiCoreTrackFromLink({
    required String source,
    required String id,
    required String title,
    required String artist,
    String? artwork,
  }) async {
    trackFromLinkCalls.add((source, id));
    return Track(
      source: source,
      id: id,
      title: title,
      artist: artist,
      artwork: artwork,
      durationSec: 0,
      url: 'https://rebuilt.example.com/$source/$id',
    );
  }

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
  Future<List<String>> crateApiLibraryFavoritesOrder() async {
    final raw = settings['fav_order_v1'] ?? '';
    return [for (final l in raw.split('\n')) if (l.isNotEmpty) l];
  }

  @override
  Future<void> crateApiLibrarySetFavoritesOrder({
    required List<String> order,
  }) async {
    settings['fav_order_v1'] = order.join('\n');
  }

  @override
  Future<void> crateApiLibraryReorderFavorites({
    required List<Track> tracks,
  }) =>
      crateApiLibrarySetFavoritesOrder(
        order: [for (final t in tracks) '${t.source}:${t.id}'],
      );

  @override
  Future<List<Track>> crateApiLibraryFavorites() async {
    // Exact same sort semantics as Rust `library.rs::favorites()`:
    // tracks not in `fav_order_v1` stay on top (newest first), then arranged.
    final list = List<Track>.of(rawFavorites);
    final order = await crateApiLibraryFavoritesOrder();
    final pos = {for (final (i, k) in order.indexed) k: i};
    final indexed = list.indexed.toList()
      ..sort((a, b) {
        final pa = pos['${a.$2.source}:${a.$2.id}'];
        final pb = pos['${b.$2.source}:${b.$2.id}'];
        final ga = pa == null ? 0 : 1;
        final gb = pb == null ? 0 : 1;
        if (ga != gb) return ga.compareTo(gb);
        if (pa != null && pb != null) return pa.compareTo(pb);
        return a.$1.compareTo(b.$1);
      });
    return [for (final e in indexed) e.$2];
  }

  @override
  Future<bool> crateApiLibraryIsFavorite({
    required String source,
    required String id,
  }) async =>
      rawFavorites.any((t) => t.source == source && t.id == id);

  @override
  Future<void> crateApiLibraryLikeTracks({required List<Track> tracks}) async {
    for (final t in tracks.reversed) {
      if (!rawFavorites.any((x) => x.source == t.source && x.id == t.id)) {
        rawFavorites.insert(0, t);
      }
    }
  }

  @override
  Future<void> crateApiLibraryUnlikeTracks({
    required List<Track> tracks,
  }) async {
    rawFavorites.removeWhere(
      (x) => tracks.any((t) => t.source == x.source && t.id == x.id),
    );
  }

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async =>
      List<PlaylistInfo>.of(storedPlaylists);

  @override
  Future<void> crateApiLibraryReorderPlaylistTracks({
    required String id,
    required List<Track> tracks,
  }) async {
    final idx = storedPlaylists.indexWhere((p) => p.id == id);
    if (idx < 0) return;
    storedPlaylists[idx] = PlaylistInfo(
      id: storedPlaylists[idx].id,
      name: storedPlaylists[idx].name,
      tracks: List<Track>.of(tracks),
    );
  }
}

class _FakeWaveAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler
    implements PolyAudioHandler {
  @override
  bool isWave = true;

  @override
  List<Track> tracks = [];

  @override
  String? loopKey;

  @override
  bool loopOn(Track t) => loopKey == '${t.source}:${t.id}';

  int currentIndex = 0;
  final List<(Track original, Track replacement)> replaceCalls = [];
  final Map<String, TrackSourceOverride> savedOverrides = {};

  @override
  Track? get current =>
      tracks.isEmpty ? null : tracks[currentIndex.clamp(0, tracks.length - 1)];

  @override
  Future<void> saveTrackSourceOverride({
    required Track original,
    required Track replacement,
  }) async {
    final raw = await getSetting(key: trackSourceOverridesSettingKey);
    final map = decodeTrackSourceOverridesJson(raw);
    putTrackSourceOverride(
      map,
      originalKey: trackSourceKey(original),
      replacement: TrackSourceOverride.fromTrack(replacement),
    );
    savedOverrides
      ..clear()
      ..addAll(map);
    await setSetting(
      key: trackSourceOverridesSettingKey,
      value: encodeTrackSourceOverridesJson(map),
    );
  }

  @override
  Future<TrackSourceReplaceResult> replaceTrackInQueue({
    required Track original,
    required Track replacement,
    bool keepPosition = true,
    bool autoPlayIfCurrent = true,
  }) async {
    replaceCalls.add((original, replacement));
    final idx = tracks.indexWhere(
      (t) => t.source == original.source && t.id == original.id,
    );
    if (idx < 0) {
      tracks = [replacement];
      currentIndex = 0;
      isWave = false;
      return TrackSourceReplaceResult.playedStandalone;
    }
    tracks[idx] = replacement;
    if (idx == currentIndex) {
      return TrackSourceReplaceResult.replacedCurrent;
    }
    return TrackSourceReplaceResult.replacedQueued;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Track _track(
  String source,
  String id,
  String title, {
  String artist = 'Daft Punk',
  String? artwork,
  double durationSec = 240,
}) =>
    Track(
      source: source,
      id: id,
      title: title,
      artist: artist,
      artwork: artwork,
      durationSec: durationSec,
      url: 'https://example.com/$source/$id',
    );

void main() {
  late _FakeSourceSwitchCore fakeCore;
  late _FakeWaveAudioHandler fakeAudio;

  setUpAll(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    fakeCore = _FakeSourceSwitchCore();
    RustLib.initMock(api: fakeCore);
    fakeAudio = _FakeWaveAudioHandler();
    app_main.audio = fakeAudio;
  });

  setUp(() {
    appLang.value = 'ru';
    resetTrackSourceSwitchForTest();
    resetSearchSourcePresetForTest();
    fakeCore.resetState();
    fakeAudio.isWave = true;
    fakeAudio.currentIndex = 0;
    fakeAudio.replaceCalls.clear();
    fakeAudio.savedOverrides.clear();
    fakeAudio.tracks = [
      _track('youtube', 'yt-censored', 'Harder Better Faster Stronger'),
      _track('soundcloud', 'sc-next', 'Instant Crush'),
    ];
  });

  tearDown(() {
    resetTrackSourceSwitchForTest();
    resetSearchSourcePresetForTest();
  });

  group('Track source switch helpers', () {
    test('buildAlternativeSourceQuery avoids duplicating artist prefix', () {
      expect(
        buildAlternativeSourceQuery(
          _track('youtube', '1', 'Voyager', artist: 'Daft Punk'),
        ),
        'Daft Punk Voyager',
      );
      expect(
        buildAlternativeSourceQuery(
          _track('youtube', '2', 'Daft Punk - Voyager', artist: 'Daft Punk'),
        ),
        'Daft Punk - Voyager',
      );
      expect(
        buildAlternativeSourceQuery(
          _track('youtube', '3', 'Solo Instrumental', artist: ''),
        ),
        'Solo Instrumental',
      );
    });

    test('alternativeProvidersForSource puts other playable providers before current and excludes metadata-only spotify', () {
      expect(
        alternativeProvidersForSource('youtube'),
        ['soundcloud', 'bandcamp', 'external', 'youtube'],
      );
      expect(
        alternativeProvidersForSource('soundcloud'),
        ['youtube', 'bandcamp', 'external', 'soundcloud'],
      );
      expect(
        alternativeProvidersForSource('external'),
        ['soundcloud', 'youtube', 'bandcamp', 'external'],
      );
      expect(
        alternativeProvidersForSource('local'),
        ['soundcloud', 'youtube', 'bandcamp', 'external'],
      );
      expect(
        alternativeProvidersForSource('spotify'),
        ['soundcloud', 'youtube', 'bandcamp', 'external'],
      );
    });

    test('trackQualityBadge, isFlacTrack, and externalSubSourceLabel classify all external IDs', () {
      final archFlac = _track('external', 'archive-flac:gd77/01.flac', 'Loser');
      final audFlac = _track('external', 'audius-flac:D7KyD', 'Loser');
      final htFlac = _track('external', 'hearthis-flac:dj/mix', 'Loser');
      final archMp3 = _track('external', 'archive:gd77/01.mp3', 'Loser');
      final audMp3 = _track('external', 'audius:D7KyD', 'Loser');
      final htMp3 = _track('external', 'hearthis:dj/mix', 'Loser');
      final piped = _track('external', 'piped:dQw4w9WgXcQ', 'Loser');
      final bili = _track('external', 'bilibili:BV1xx411c7mD', 'Loser');
      final otherExt = _track('external', 'custom:123', 'Loser');
      final scTricky = _track('soundcloud', 'archive-flac:fake', 'Loser');

      expect(trackQualityBadge(archFlac), 'FLAC');
      expect(trackQualityBadge(audFlac), 'FLAC');
      expect(trackQualityBadge(htFlac), 'FLAC');
      expect(isFlacTrack(archFlac), isTrue);
      expect(isFlacTrack(audFlac), isTrue);
      expect(isFlacTrack(htFlac), isTrue);

      expect(trackQualityBadge(audMp3), '320k');
      expect(trackQualityBadge(htMp3), '320k');
      expect(trackQualityBadge(piped), 'OPUS');
      expect(trackQualityBadge(bili), 'HQ');
      expect(trackQualityBadge(archMp3), isNull);
      expect(trackQualityBadge(otherExt), isNull);
      expect(trackQualityBadge(scTricky), isNull);
      expect(isFlacTrack(audMp3), isFalse);
      expect(isFlacTrack(scTricky), isFalse);

      expect(externalSubSourceLabel(archFlac), 'Archive.org');
      expect(externalSubSourceLabel(archMp3), 'Archive.org');
      expect(externalSubSourceLabel(audFlac), 'Audius');
      expect(externalSubSourceLabel(audMp3), 'Audius');
      expect(externalSubSourceLabel(htFlac), 'Hearthis');
      expect(externalSubSourceLabel(htMp3), 'Hearthis');
      expect(externalSubSourceLabel(piped), 'Piped');
      expect(externalSubSourceLabel(bili), 'Bilibili');
      appLang.value = 'ru';
      expect(externalSubSourceLabel(otherExt), 'Сторонний');
      appLang.value = 'en';
      expect(externalSubSourceLabel(otherExt), 'Third-party');
    });

    test('rankAlternativeSourceTracks boosts matching FLAC tracks to the top without letting unrelated FLAC win', () {
      final orig = _track(
        'youtube',
        'yt-1',
        'Loser',
        artist: 'Tame Impala',
        durationSec: 230,
      );
      final ranked = rankAlternativeSourceTracks(orig, [
        _track('soundcloud', 'sc-1', 'Loser', artist: 'Tame Impala', durationSec: 230),
        _track('external', 'audius:aud1', 'Loser', artist: 'Tame Impala', durationSec: 230),
        _track('external', 'archive-flac:ti/loser.flac', 'Loser', artist: 'Tame Impala', durationSec: 231),
        _track('external', 'archive-flac:other/symphony.flac', 'Symphony No 9', artist: 'Beethoven', durationSec: 900),
      ]);

      expect(ranked.map((t) => '${t.source}:${t.id}').toList(), [
        'external:archive-flac:ti/loser.flac',
        'soundcloud:sc-1',
        'external:audius:aud1',
        'external:archive-flac:other/symphony.flac',
      ]);
    });

    test('searchAlternativeTrackSources merges server external Archive.org FLAC with deduplication and excludes spotify', () async {
      final orig = _track('youtube', 'yt-1', 'Nightcall', artist: 'Kavinsky', durationSec: 258);
      fakeCore.resultsBySource = {
        'soundcloud': [_track('soundcloud', 'sc-1', 'Nightcall', artist: 'Kavinsky', durationSec: 258)],
        'external': [
          _track('external', 'audius:dup1', 'Nightcall', artist: 'Kavinsky', durationSec: 258),
        ],
      };

      debugIsSignedInOverride = () => true;
      debugServerSearchOverride = ({required String query, required String source}) async {
        if (source == 'spotify') {
          return [
            {
              'source': 'spotify',
              'id': 'spServer12345678901234',
              'title': 'Nightcall',
              'artist': 'Kavinsky',
              'duration_sec': 258.0,
            },
          ];
        }
        return const [];
      };
      debugExternalSignedInOverride = () => true;
      debugExternalServerSearchOverride = ({required String query}) async => [
            {
              'source': 'external',
              'id': 'archive-flac:kavinsky/nightcall.flac',
              'title': 'Nightcall',
              'artist': 'Kavinsky',
              'duration_sec': 258.0,
            },
            {
              'source': 'external',
              'id': 'audius:dup1',
              'title': 'Nightcall',
              'artist': 'Kavinsky',
              'duration_sec': 258.0,
            },
          ];

      final res = await searchAlternativeTrackSources(orig);
      final keys = res.map((t) => '${t.source}:${t.id}').toList();
      expect(keys.first, 'external:archive-flac:kavinsky/nightcall.flac');
      expect(keys.any((k) => k.startsWith('spotify:')), isFalse);
      expect(keys.where((k) => k == 'external:audius:dup1').length, 1);
    });

    test('rankAlternativeSourceTracks excludes exact original, deduplicates, and prefers alt provider + matching meta', () {
      final orig = _track(
        'youtube',
        'yt-1',
        'Nightcall',
        artist: 'Kavinsky',
        durationSec: 258,
      );
      final ranked = rankAlternativeSourceTracks(orig, [
        orig,
        _track('youtube', 'yt-2', 'Nightcall (Uncensored)', artist: 'Kavinsky', durationSec: 259),
        _track('soundcloud', 'sc-1', 'Nightcall', artist: 'Kavinsky', durationSec: 258),
        _track('soundcloud', 'sc-1', 'Nightcall dup', artist: 'Kavinsky', durationSec: 258),
        _track('bandcamp', 'bc-1', 'Random Ambient Mix', artist: 'Other', durationSec: 620),
      ]);

      expect(ranked.map((t) => '${t.source}:${t.id}').toList(), [
        'soundcloud:sc-1',
        'youtube:yt-2',
        'bandcamp:bc-1',
      ]);
    });

    test('searchAlternativeTrackSources tolerates partial provider errors', () async {
      final orig = _track('youtube', 'yt-1', 'Nightcall', artist: 'Kavinsky');
      fakeCore.failingSources = {'bandcamp', 'spotify'};
      fakeCore.resultsBySource = {
        'soundcloud': [_track('soundcloud', 'sc-1', 'Nightcall', artist: 'Kavinsky')],
        'youtube': [orig, _track('youtube', 'yt-alt', 'Nightcall (Album)', artist: 'Kavinsky')],
      };

      final res = await searchAlternativeTrackSources(orig);
      expect(res.map((t) => '${t.source}:${t.id}').toList(), [
        'soundcloud:sc-1',
        'youtube:yt-alt',
      ]);
    });

    test('replaceMatchingTracksInList swaps matching entries in-place', () {
      final a = _track('youtube', 'yt-1', 'Song A');
      final b = _track('soundcloud', 'sc-2', 'Song B');
      final repl = _track('soundcloud', 'sc-1', 'Song A (Uncensored)');
      final list = <Track>[a, b, a];

      final count = replaceMatchingTracksInList(list, a, repl);
      expect(count, 2);
      expect(list.map((t) => '${t.source}:${t.id}').toList(), [
        'soundcloud:sc-1',
        'soundcloud:sc-2',
        'soundcloud:sc-1',
      ]);
    });

    test('replaceTrackInPlacePreservingOrder keeps exact slot and avoids duplicates', () {
      final t0 = _track('youtube', '0', 'T0');
      final t1Old = _track('youtube', '1-old', 'T1 Censored');
      final t1New = _track('soundcloud', '1-new', 'T1 Uncensored');
      final t2 = _track('bandcamp', '2', 'T2');

      // Middle replacement preserves exact index 1.
      final updated = replaceTrackInPlacePreservingOrder([t0, t1Old, t2], t1Old, t1New);
      expect(updated?.map(trackSourceKey).toList(), [
        'youtube:0',
        'soundcloud:1-new',
        'bandcamp:2',
      ]);

      // Absent track -> null.
      expect(replaceTrackInPlacePreservingOrder([t0, t2], t1Old, t1New), isNull);

      // Replacement already present elsewhere -> drops old without duplicating new.
      final deduped = replaceTrackInPlacePreservingOrder([t0, t1Old, t2, t1New], t1Old, t1New);
      expect(deduped?.map(trackSourceKey).toList(), [
        'youtube:0',
        'bandcamp:2',
        'soundcloud:1-new',
      ]);
    });
  });

  group('Persistent track source overrides (chaining, cycles, LRU, playback resolution)', () {
    test('encode/decode roundtrip omits ephemeral URLs, ignores malformed/self entries, and trims to LRU cap', () {
      final map = <String, TrackSourceOverride>{};
      for (var i = 0; i < 6; i++) {
        putTrackSourceOverride(
          map,
          originalKey: 'youtube:old-$i',
          replacement: TrackSourceOverride.fromTrack(
            _track(
              'soundcloud',
              'new-$i',
              'Track $i',
              artwork: 'https://art.example/$i.jpg',
              durationSec: 180.25,
            ),
          ),
          maxEntries: 4,
        );
      }

      // Oldest 2 entries (0, 1) evicted; newest 4 (2, 3, 4, 5) retained.
      expect(map.keys.toList(), [
        'youtube:old-2',
        'youtube:old-3',
        'youtube:old-4',
        'youtube:old-5',
      ]);

      final encoded = encodeTrackSourceOverridesJson(map);
      expect(encoded.contains('example.com'), isFalse);

      final decoded = decodeTrackSourceOverridesJson(encoded);
      expect(decoded.keys.toList(), map.keys.toList());
      expect(decoded['youtube:old-5']?.key, 'soundcloud:new-5');
      expect(decoded['youtube:old-5']?.artwork, 'https://art.example/5.jpg');
      expect(decoded['youtube:old-5']?.durationSec, 180.25);

      // Self-loop & malformed JSON entries are ignored safely.
      final dirty = decodeTrackSourceOverridesJson(
        '{"youtube:a":{"s":"youtube","i":"a","t":"Self"},"bad":123,"youtube:b":{"s":"soundcloud","i":"c","t":"Good","a":"Art","d":99}}',
      );
      expect(dirty.keys.toList(), ['youtube:b']);
    });

    test('chaining A -> B -> C flattens cleanly and cycle A -> B -> C -> A resolves without loops', () {
      final a = _track('youtube', 'a', 'Track A');
      final b = _track('soundcloud', 'b', 'Track B');
      final c = _track('bandcamp', 'c', 'Track C');
      final map = <String, TrackSourceOverride>{};

      // A -> B
      putTrackSourceOverride(
        map,
        originalKey: trackSourceKey(a),
        replacement: TrackSourceOverride.fromTrack(b),
      );
      expect(resolveTrackSourceOverrideFromMap(map, trackSourceKey(a))?.key, 'soundcloud:b');

      // B -> C: flattens A -> C and B -> C
      putTrackSourceOverride(
        map,
        originalKey: trackSourceKey(b),
        replacement: TrackSourceOverride.fromTrack(c),
      );
      expect(map[trackSourceKey(a)]?.key, 'bandcamp:c');
      expect(map[trackSourceKey(b)]?.key, 'bandcamp:c');
      expect(resolveTrackSourceOverrideFromMap(map, trackSourceKey(a))?.key, 'bandcamp:c');

      // C -> A: removes self-loop on A, rewrites B -> A and C -> A
      putTrackSourceOverride(
        map,
        originalKey: trackSourceKey(c),
        replacement: TrackSourceOverride.fromTrack(a),
      );
      expect(map.containsKey(trackSourceKey(a)), isFalse);
      expect(resolveTrackSourceOverrideFromMap(map, trackSourceKey(a)), isNull);
      expect(resolveTrackSourceOverrideFromMap(map, trackSourceKey(b))?.key, 'youtube:a');
      expect(resolveTrackSourceOverrideFromMap(map, trackSourceKey(c))?.key, 'youtube:a');

      // Hand-crafted cyclic map X -> Y -> X terminates safely without infinite recursion.
      final cyclic = <String, TrackSourceOverride>{
        'youtube:x': TrackSourceOverride.fromTrack(_track('soundcloud', 'y', 'Y')),
        'soundcloud:y': TrackSourceOverride.fromTrack(_track('youtube', 'x', 'X')),
      };
      expect(resolveTrackSourceOverrideFromMap(cyclic, 'youtube:x'), isNull);
    });

    test('PolyAudioHandler saves overrides and resolves oldTrack -> newTrack across restarts', () async {
      final oldTrack = _track('youtube', 'yt-censored', 'Song (Clean)', durationSec: 210);
      final newTrack = _track(
        'soundcloud',
        'sc-explicit',
        'Song (Uncensored)',
        artwork: 'https://art.example/sc.jpg',
        durationSec: 215,
      );
      final untouched = _track('bandcamp', 'bc-other', 'Other Song', durationSec: 190);

      final writerHandler = PolyAudioHandler();
      await writerHandler.saveTrackSourceOverride(
        original: oldTrack,
        replacement: newTrack,
      );

      // Verify persisted JSON setting was written.
      final rawSetting = await getSetting(key: trackSourceOverridesSettingKey);
      expect(rawSetting, isNotNull);
      expect(rawSetting, contains('sc-explicit'));

      // Fresh handler (simulates app restart with empty memory cache).
      final freshHandler = PolyAudioHandler();
      final resolvedList = await freshHandler.resolveTracksWithSourceOverrides([
        untouched,
        oldTrack,
      ]);

      expect(resolvedList.length, 2);
      expect(trackSourceKey(resolvedList[0]), 'bandcamp:bc-other');
      expect(trackSourceKey(resolvedList[1]), 'soundcloud:sc-explicit');
      expect(resolvedList[1].title, 'Song (Uncensored)');
      expect(resolvedList[1].durationSec, 215);
      expect(resolvedList[1].url, 'https://rebuilt.example.com/soundcloud/sc-explicit');
      expect(fakeCore.trackFromLinkCalls, [('soundcloud', 'sc-explicit')]);
    });
  });

  group('applyTrackSourceSwitch: Always vs Just once & library order preservation', () {
    test('smart default chooses Always for Favorites/Playlist tracks and Just once otherwise', () async {
      final favTrack = _track('youtube', 'yt-fav', 'Liked Song');
      final plTrack = _track('youtube', 'yt-pl', 'Playlist Song');
      final looseTrack = _track('youtube', 'yt-loose', 'Random Search Song');

      await likeTracks(tracks: [favTrack]);
      fakeCore.storedPlaylists.add(
        PlaylistInfo(id: 'pl1', name: 'Workout', tracks: [plTrack]),
      );

      expect(await defaultTrackSourceSwitchScope(favTrack), TrackSourceSwitchScope.always);
      expect(await defaultTrackSourceSwitchScope(plTrack), TrackSourceSwitchScope.always);
      expect(await defaultTrackSourceSwitchScope(looseTrack), TrackSourceSwitchScope.once);
    });

    test('Just once updates queue only and leaves Favorites, Playlists, and existing Always overrides untouched', () async {
      final f0 = _track('youtube', 'f0', 'First');
      final f1Old = fakeAudio.tracks.first; // youtube:yt-censored
      final f2 = _track('bandcamp', 'f2', 'Third');
      final savedAlways = _track('soundcloud', 'sc-saved', 'Saved Uncensored');
      final oneOff = _track('spotify', 'sp-once', 'One-off Pick');

      await likeTracks(tracks: [f0, f1Old, f2]);
      fakeCore.storedPlaylists.add(
        PlaylistInfo(id: 'p1', name: 'Mix', tracks: [f0, f1Old, f2]),
      );
      await fakeAudio.saveTrackSourceOverride(
        original: f1Old,
        replacement: savedAlways,
      );

      final favVerBefore = favoritesVersion.value;
      final plVerBefore = playlistsVersion.value;

      final report = await applyTrackSourceSwitch(
        original: f1Old,
        replacement: oneOff,
        scope: TrackSourceSwitchScope.once,
        handler: fakeAudio,
      );

      expect(report.queueResult, TrackSourceReplaceResult.replacedCurrent);
      expect(report.overrideSaved, isFalse);
      expect(report.updatedFavorites, isFalse);
      expect(report.updatedPlaylists, 0);

      // Active queue plays the one-off choice.
      expect(trackSourceKey(fakeAudio.tracks.first), 'spotify:sp-once');
      expect(fakeAudio.isWave, isTrue);

      // Favorites & Playlists completely untouched.
      expect((await favorites()).map(trackSourceKey).toList(), [
        'youtube:f0',
        'youtube:yt-censored',
        'bandcamp:f2',
      ]);
      expect((await playlists()).first.tracks.map(trackSourceKey).toList(), [
        'youtube:f0',
        'youtube:yt-censored',
        'bandcamp:f2',
      ]);
      expect(favoritesVersion.value, favVerBefore);
      expect(playlistsVersion.value, plVerBefore);

      // Previously saved Always override is preserved untouched!
      final overrides = decodeTrackSourceOverridesJson(
        await getSetting(key: trackSourceOverridesSettingKey),
      );
      expect(overrides[trackSourceKey(f1Old)]?.key, 'soundcloud:sc-saved');
    });

    test('Always updates queue, saves override, replaces in-place in Favorites & Playlists preserving exact order', () async {
      final f0 = _track('youtube', 'f0', 'Top Favorite');
      final f1 = _track('soundcloud', 'f1', 'Second Favorite');
      final f2Old = fakeAudio.tracks.first; // youtube:yt-censored
      final f3 = _track('bandcamp', 'f3', 'Bottom Favorite');
      final f2New = _track('soundcloud', 'sc-uncensored', 'HBFS (Uncensored)', durationSec: 245);

      // Seed Favorites in exact order [f0, f1, f2Old, f3]
      await likeTracks(tracks: [f0, f1, f2Old, f3]);
      expect((await favorites()).map(trackSourceKey).toList(), [
        'youtube:f0',
        'soundcloud:f1',
        'youtube:yt-censored',
        'bandcamp:f3',
      ]);

      // Seed 3 playlists: p1 has f2Old at index 1, p2 has f2Old at index 2, p3 doesn't have f2Old
      fakeCore.storedPlaylists.addAll([
        PlaylistInfo(id: 'p1', name: 'Gym', tracks: [f0, f2Old, f3]),
        PlaylistInfo(id: 'p2', name: 'Drive', tracks: [f1, f3, f2Old]),
        PlaylistInfo(id: 'p3', name: 'Chill', tracks: [f0, f1]),
      ]);

      final favVerBefore = favoritesVersion.value;
      final plVerBefore = playlistsVersion.value;

      final report = await applyTrackSourceSwitch(
        original: f2Old,
        replacement: f2New,
        scope: TrackSourceSwitchScope.always,
        handler: fakeAudio,
      );

      expect(report.queueResult, TrackSourceReplaceResult.replacedCurrent);
      expect(report.overrideSaved, isTrue);
      expect(report.updatedFavorites, isTrue);
      expect(report.updatedPlaylists, 2);
      expect(favoritesVersion.value, favVerBefore + 1);
      expect(playlistsVersion.value, plVerBefore + 1);

      // 1. Active queue updated without resetting My Wave
      expect(fakeAudio.isWave, isTrue);
      expect(trackSourceKey(fakeAudio.tracks.first), 'soundcloud:sc-uncensored');

      // 2. Favorites kept EXACT slot (index 2 of 4 — NOT jumped to top or bottom!)
      expect((await favorites()).map(trackSourceKey).toList(), [
        'youtube:f0',
        'soundcloud:f1',
        'soundcloud:sc-uncensored',
        'bandcamp:f3',
      ]);

      // Liking a brand new track afterwards puts it at top while preserving our replaced slot!
      final brandNew = _track('youtube', 'f-brand-new', 'Brand New');
      await likeTracks(tracks: [brandNew]);
      expect((await favorites()).map(trackSourceKey).toList(), [
        'youtube:f-brand-new',
        'youtube:f0',
        'soundcloud:f1',
        'soundcloud:sc-uncensored',
        'bandcamp:f3',
      ]);

      // 3. Playlists kept EXACT positions in p1 and p2; p3 untouched
      final plsAfter = await playlists();
      expect(plsAfter[0].tracks.map(trackSourceKey).toList(), [
        'youtube:f0',
        'soundcloud:sc-uncensored',
        'bandcamp:f3',
      ]);
      expect(plsAfter[1].tracks.map(trackSourceKey).toList(), [
        'soundcloud:f1',
        'bandcamp:f3',
        'soundcloud:sc-uncensored',
      ]);
      expect(plsAfter[2].tracks.map(trackSourceKey).toList(), [
        'youtube:f0',
        'soundcloud:f1',
      ]);

      // 4. Subsequent playback of oldTrack (e.g. from Search/History) resolves to f2New!
      final freshHandler = PolyAudioHandler();
      final resolved = await freshHandler.resolveTrackWithSourceOverride(f2Old);
      expect(trackSourceKey(resolved), 'soundcloud:sc-uncensored');
      expect(resolved.durationSec, 245);
    });

    test('Always preserves custom fav_order_v1 when replacing slot 0', () async {
      final f0Old = _track('youtube', 'f0-old', 'First Censored');
      final f1 = _track('soundcloud', 'f1', 'Second');
      final f0New = _track('bandcamp', 'f0-new', 'First Uncensored');

      await likeTracks(tracks: [f0Old, f1]);
      await reorderFavorites(tracks: [f0Old, f1]);

      await applyTrackSourceSwitch(
        original: f0Old,
        replacement: f0New,
        scope: TrackSourceSwitchScope.always,
        handler: fakeAudio,
      );

      expect((await favorites()).map(trackSourceKey).toList(), [
        'bandcamp:f0-new',
        'soundcloud:f1',
      ]);
    });
  });

  group('Track source switch UI, toggle & My Wave preservation', () {
    testWidgets('mobile ⋮ menu opens bottom sheet with default Just once for non-library track and swaps in-place', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final orig = fakeAudio.tracks.first;
      final scAlt = _track(
        'soundcloud',
        'sc-uncensored',
        'Harder Better Faster Stronger (Uncensored)',
        durationSec: 242,
      );
      final spAlt = _track(
        'spotify',
        'sp-alt',
        'Harder Better Faster Stronger',
        durationSec: 241,
      );
      fakeCore.resultsBySource = {
        'soundcloud': [scAlt],
        'spotify': [spAlt],
      };

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.light(useMaterial3: true).copyWith(
            scaffoldBackgroundColor: const Color(0xFFF4F3EE),
          ),
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => showTrackMenu(ctx, orig),
                  child: const Text('Track Menu'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Track Menu'));
      await tester.pumpAndSettle();

      expect(find.text('Другой источник'), findsOneWidget);
      await tester.tap(find.text('Другой источник'));
      await tester.pumpAndSettle();

      expect(find.text('Всегда'), findsOneWidget);
      expect(find.text('Только сейчас'), findsOneWidget);
      expect(find.text('Только для текущего прослушивания'), findsOneWidget);
      expect(find.text('Harder Better Faster Stronger (Uncensored)'), findsOneWidget);
      expect(find.text('Текущий: YouTube'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('Harder Better Faster Stronger (Uncensored)'));
      await tester.pumpAndSettle();

      expect(fakeAudio.isWave, isTrue);
      expect(fakeAudio.tracks.length, 2);
      expect(fakeAudio.tracks.first.source, 'soundcloud');
      expect(fakeAudio.tracks.first.id, 'sc-uncensored');
      expect(fakeAudio.tracks[1].id, 'sc-next');
      expect(find.text('Источник заменён: SoundCloud'), findsOneWidget);
      // Since default was Just once, no persistent override was written.
      expect(await getSetting(key: trackSourceOverridesSettingKey), isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('liked track defaults to Always, shows RU micro-hint, and saves in-place in Favorites', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final f0 = _track('youtube', 'fav-top', 'Top Track');
      final orig = fakeAudio.tracks.first; // youtube:yt-censored
      final f2 = _track('bandcamp', 'fav-bot', 'Bottom Track');
      final scAlt = _track('soundcloud', 'sc-clean', 'HBFS Uncensored', durationSec: 244);

      await likeTracks(tracks: [f0, orig, f2]);
      fakeCore.resultsBySource = {'soundcloud': [scAlt]};

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => showTrackSourceSwitchSheet(
                    ctx,
                    orig,
                    handler: fakeAudio,
                  ),
                  child: const Text('Open Liked'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Liked'));
      await tester.pumpAndSettle();

      // Smart default for a liked track -> Always!
      expect(find.text('Всегда'), findsOneWidget);
      expect(find.text('Только сейчас'), findsOneWidget);
      expect(find.text('Сохранит новый источник для этого трека'), findsOneWidget);

      await tester.tap(find.text('HBFS Uncensored'));
      await tester.pumpAndSettle();

      expect(find.text('Источник сохранён: SoundCloud'), findsOneWidget);
      expect((await favorites()).map(trackSourceKey).toList(), [
        'youtube:fav-top',
        'soundcloud:sc-clean',
        'bandcamp:fav-bot',
      ]);
      final overrides = decodeTrackSourceOverridesJson(
        await getSetting(key: trackSourceOverridesSettingKey),
      );
      expect(overrides[trackSourceKey(orig)]?.key, 'soundcloud:sc-clean');
      expect(tester.takeException(), isNull);
    });

    testWidgets('liked track can be flipped from Always to Just once in 1 tap without modifying Favorites', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final orig = fakeAudio.tracks.first;
      final scAlt = _track('soundcloud', 'sc-temp', 'HBFS Temp');
      await likeTracks(tracks: [orig]);

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => showTrackSourceSwitchSheet(
                    ctx,
                    orig,
                    handler: fakeAudio,
                    searchFn: (q, src) async =>
                        src == 'soundcloud' ? [scAlt] : const <Track>[],
                  ),
                  child: const Text('Open Flip'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Flip'));
      await tester.pumpAndSettle();

      expect(find.text('Сохранит новый источник для этого трека'), findsOneWidget);

      // Flip to Just once
      await tester.tap(find.text('Только сейчас'));
      await tester.pumpAndSettle();
      expect(find.text('Только для текущего прослушивания'), findsOneWidget);

      await tester.tap(find.text('HBFS Temp'));
      await tester.pumpAndSettle();

      expect(find.text('Источник заменён: SoundCloud'), findsOneWidget);
      expect(trackSourceKey(fakeAudio.tracks.first), 'soundcloud:sc-temp');
      // Favorites still holds original track; override map still empty.
      expect((await favorites()).map(trackSourceKey).toList(), ['youtube:yt-censored']);
      expect(await getSetting(key: trackSourceOverridesSettingKey), isNull);
      expect(tester.takeException(), isNull);
    });

    testWidgets('desktop ⋮ dropdown opens modal dialog in Flow Matrix dark, filters providers, and supports Escape', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final orig = fakeAudio.tracks.first;
      fakeCore.resultsBySource = {
        'soundcloud': [_track('soundcloud', 'sc-1', 'HBFS SoundCloud')],
        'bandcamp': [_track('bandcamp', 'bc-1', 'HBFS Bandcamp')],
      };

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true).copyWith(
            scaffoldBackgroundColor: const Color(0xFF000000),
          ),
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => showTrackMenu(
                    ctx,
                    orig,
                    anchor: const Offset(400, 260),
                  ),
                  child: const Text('Desktop Menu'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Desktop Menu'));
      await tester.pumpAndSettle();

      expect(find.text('Другой источник'), findsOneWidget);
      await tester.tap(find.text('Другой источник'));
      await tester.pumpAndSettle();

      expect(find.byType(Dialog), findsOneWidget);
      expect(find.text('HBFS SoundCloud'), findsOneWidget);
      expect(find.text('HBFS Bandcamp'), findsOneWidget);

      // Filter to Bandcamp only
      await tester.ensureVisible(find.text('Bandcamp · 1'));
      await tester.pump();
      await tester.tap(find.text('Bandcamp · 1'));
      await tester.pump();
      expect(find.text('HBFS Bandcamp'), findsOneWidget);
      expect(find.text('HBFS SoundCloud'), findsNothing);

      // Escape dismisses cleanly without replacing
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
      expect(fakeAudio.replaceCalls, isEmpty);
      expect(tester.takeException(), isNull);
    });

    testWidgets('English localization renders Always / Just once toggle, hints, and Source saved snackbar', (tester) async {
      appLang.value = 'en';
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final orig = fakeAudio.tracks.first;
      final alt = _track('soundcloud', 'sc-en', 'HBFS Alt');

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.light(useMaterial3: true),
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => showTrackSourceSwitchSheet(
                    ctx,
                    orig,
                    handler: fakeAudio,
                    searchFn: (q, src) async =>
                        src == 'soundcloud' ? [alt] : const <Track>[],
                  ),
                  child: const Text('Open EN'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open EN'));
      await tester.pumpAndSettle();

      expect(find.text('Switch source'), findsOneWidget);
      expect(find.text('Current: YouTube'), findsOneWidget);
      expect(find.text('Always'), findsOneWidget);
      expect(find.text('Just once'), findsOneWidget);
      expect(find.text('Current queue only'), findsOneWidget);
      expect(find.text('All · 1'), findsOneWidget);

      // Switch to Always in EN
      await tester.tap(find.text('Always'));
      await tester.pumpAndSettle();
      expect(find.text('Saves this source for future plays'), findsOneWidget);

      await tester.tap(find.text('HBFS Alt'));
      await tester.pumpAndSettle();

      expect(find.text('Source saved: SoundCloud'), findsOneWidget);
      expect(fakeAudio.isWave, isTrue);
      final overrides = decodeTrackSourceOverridesJson(
        await getSetting(key: trackSourceOverridesSettingKey),
      );
      expect(overrides[trackSourceKey(orig)]?.key, 'soundcloud:sc-en');
      expect(tester.takeException(), isNull);
    });

    testWidgets('Сторонние underline-tab renders crisp FLAC inverted badge, hairline 320k/OPUS/HQ chips, sub-source labels, and switches source cleanly', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final orig = fakeAudio.tracks.first; // youtube:yt-censored
      final extFlac = _track(
        'external',
        'archive-flac:daftpunk/hbfs.flac',
        'Harder Better Faster Stronger',
        artist: 'Daft Punk',
        durationSec: 240,
      );
      final ext320 = _track(
        'external',
        'audius:D7KyD',
        'Harder Better Faster Stronger (Remix)',
        artist: 'Daft Punk',
        durationSec: 238,
      );
      final extOpus = _track(
        'external',
        'piped:dQw4w9WgXcQ',
        'Harder Better Faster Stronger (Live)',
        artist: 'Daft Punk',
        durationSec: 245,
      );
      final extHq = _track(
        'external',
        'bilibili:BV1xx411c7mD',
        'Harder Better Faster Stronger (Bili)',
        artist: 'Daft Punk',
        durationSec: 241,
      );
      final scTrack = _track(
        'soundcloud',
        'sc-alt',
        'Harder Better Faster Stronger (SC)',
        artist: 'Daft Punk',
        durationSec: 240,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true).copyWith(
            scaffoldBackgroundColor: const Color(0xFF000000),
          ),
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => showTrackSourceSwitchSheet(
                    ctx,
                    orig,
                    handler: fakeAudio,
                    searchFn: (q, src) async {
                      if (src == 'soundcloud') return [scTrack];
                      if (src == 'external') {
                        return [ext320, extHq, extOpus, extFlac];
                      }
                      return const <Track>[];
                    },
                  ),
                  child: const Text('Open External Dark'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open External Dark'));
      await tester.pumpAndSettle();

      // Сторонние underline-tab shows count of 4 external tracks
      final extTab = find.byKey(const ValueKey('source_switch_tab_external'));
      expect(extTab, findsOneWidget);
      expect(find.text('Сторонние · 4'), findsOneWidget);

      // Switch to Сторонние tab
      await tester.ensureVisible(extTab);
      await tester.pump();
      await tester.tap(extTab);
      await tester.pumpAndSettle();

      // Only external tracks visible (SoundCloud track filtered out)
      expect(find.text('Harder Better Faster Stronger (SC)'), findsNothing);
      expect(find.text('FLAC'), findsOneWidget);
      expect(find.text('320k'), findsOneWidget);
      expect(find.text('OPUS'), findsOneWidget);
      expect(find.text('HQ'), findsOneWidget);

      // Sub-source names shown cleanly
      expect(find.text('Archive.org'), findsOneWidget);
      expect(find.text('Audius'), findsOneWidget);
      expect(find.text('Piped'), findsOneWidget);
      expect(find.text('Bilibili'), findsOneWidget);

      // Verify FLAC inverted dark-mode badge styling (#FFFFFF bg, #000000 text)
      final flacText = tester.widget<Text>(find.text('FLAC'));
      expect(flacText.style?.color, const Color(0xFF000000));
      expect(flacText.style?.fontWeight, FontWeight.w800);
      final flacBox = tester.widget<Container>(
        find.ancestor(of: find.text('FLAC'), matching: find.byType(Container)).first,
      );
      expect((flacBox.decoration as BoxDecoration?)?.color, const Color(0xFFFFFFFF));

      // Verify FLAC track is placed above the non-FLAC 320k track
      final flacY = tester.getTopLeft(find.text('Archive.org')).dy;
      final mp3Y = tester.getTopLeft(find.text('Audius')).dy;
      expect(flacY, lessThan(mp3Y));

      // Picking the Archive.org FLAC track swaps in-place and shows Archive.org in snackbar
      await tester.tap(find.text('Archive.org'));
      await tester.pumpAndSettle();

      expect(fakeAudio.tracks.first.source, 'external');
      expect(fakeAudio.tracks.first.id, 'archive-flac:daftpunk/hbfs.flac');
      expect(find.text('Источник заменён: Archive.org'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('Flow Paper light mode renders dark inverted FLAC badge and EN Third-party tab', (tester) async {
      appLang.value = 'en';
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final orig = fakeAudio.tracks.first;
      final extFlac = _track(
        'external',
        'audius-flac:D7KyD',
        'Harder Better Faster Stronger',
        artist: 'Daft Punk',
        durationSec: 240,
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.light(useMaterial3: true).copyWith(
            scaffoldBackgroundColor: const Color(0xFFF4F3EE),
          ),
          home: Scaffold(
            body: Center(
              child: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => showTrackSourceSwitchSheet(
                    ctx,
                    orig,
                    handler: fakeAudio,
                    searchFn: (q, src) async =>
                        src == 'external' ? [extFlac] : const <Track>[],
                  ),
                  child: const Text('Open External Light'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open External Light'));
      await tester.pumpAndSettle();

      expect(find.text('Third-party · 1'), findsOneWidget);
      expect(find.text('FLAC'), findsOneWidget);
      expect(find.text('Audius'), findsOneWidget);

      // Verify FLAC inverted light-mode badge styling (#141416 bg, #FFFFFF text)
      final flacText = tester.widget<Text>(find.text('FLAC'));
      expect(flacText.style?.color, const Color(0xFFFFFFFF));
      final flacBox = tester.widget<Container>(
        find.ancestor(of: find.text('FLAC'), matching: find.byType(Container)).first,
      );
      expect((flacBox.decoration as BoxDecoration?)?.color, const Color(0xFF141416));
      expect(tester.takeException(), isNull);
    });
  });
}
