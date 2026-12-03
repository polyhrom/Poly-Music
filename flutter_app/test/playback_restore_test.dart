import 'dart:async';
import 'dart:convert';

import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:poly_music/audio.dart';
import 'package:poly_music/desktop/win_just_audio.dart';
import 'package:poly_music/settings_page.dart' show incognitoOn;
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/web_core.dart';

class _FakePlaybackCore extends WebRustCore {
  final Map<String, String> settings = {};
  final List<Track> imported = [];
  int importedCalls = 0;
  int trackFromLinkCalls = 0;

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
  Future<List<Track>> crateApiLibraryImportedTracks() async {
    importedCalls++;
    return List<Track>.of(imported);
  }

  @override
  Future<Track> crateApiCoreTrackFromLink({
    required String source,
    required String id,
    required String title,
    required String artist,
    String? artwork,
  }) async {
    trackFromLinkCalls++;
    if (source != 'youtube' && source != 'soundcloud' && source != 'bandcamp') {
      throw StateError('unsupported source');
    }
    return Track(
      source: source,
      id: id,
      title: title,
      artist: artist,
      artwork: artwork,
      durationSec: 0,
      url: 'http://127.0.0.1:45123/t/$source/$id',
    );
  }
}

class _LoadCall {
  const _LoadCall(this.deck, this.url, this.initialPosSec);
  final int deck;
  final String url;
  final double initialPosSec;
}

class _RecordingWinAudioBridge implements WinAudioBridge {
  final List<_LoadCall> loadCalls = [];
  int playCalls = 0;
  int pauseCalls = 0;
  int stopCalls = 0;
  bool failNextLoad = false;
  Completer<void>? blockLoad;
  double defaultDurationSec = 180.0;

  final List<bool> _playing = [false, false];
  final List<double> _pos = [0.0, 0.0];

  @override
  Future<double> load(int deck, String urlOrPath, double initialPosSec) async {
    loadCalls.add(_LoadCall(deck, urlOrPath, initialPosSec));
    final blocker = blockLoad;
    if (blocker != null) {
      await blocker.future;
    }
    if (failNextLoad) {
      failNextLoad = false;
      throw StateError('offline_network_error');
    }
    _playing[deck] = false;
    _pos[deck] = initialPosSec;
    return defaultDurationSec;
  }

  @override
  Future<void> play(int deck) async {
    playCalls++;
    _playing[deck] = true;
  }

  @override
  Future<void> pause(int deck) async {
    pauseCalls++;
    _playing[deck] = false;
  }

  @override
  Future<void> stop(int deck) async {
    stopCalls++;
    _playing[deck] = false;
    _pos[deck] = 0.0;
  }

  @override
  Future<void> seek(int deck, double positionSec) async {
    _pos[deck] = positionSec;
  }

  @override
  Future<void> setVolume(int deck, double volume) async {}

  @override
  Future<void> setSpeed(int deck, double speed) async {}

  @override
  Future<void> setEq(int deck, double bassDb, double midDb, double trebleDb) async {}

  @override
  Future<WinAudioDeckSnapshot> poll(int deck) async => WinAudioDeckSnapshot(
        playing: _playing[deck],
        completed: false,
        loading: false,
        positionSec: _pos[deck],
        durationSec: defaultDurationSec,
      );
}

class _DummyRoomLink implements RoomLink {
  @override
  bool get applying => false;
  @override
  void advanced(int from) {}
  @override
  void local(String action, {int? positionMs, int? index}) {}
  @override
  void localQueue(List<Track> list, int index) {}
  @override
  Future<void> send(String action, [Map<String, dynamic> extra = const {}]) async {}
}

Track _track(int n, {String source = 'youtube', double dur = 200.0}) => Track(
      source: source,
      id: 'id_$n',
      title: 'Title $n',
      artist: 'Artist $n',
      artwork: 'https://i.ytimg.com/vi/id_$n/hqdefault.jpg',
      durationSec: dur,
      url: 'http://127.0.0.1:49999/t/$source/ephemeral_$n?token=secret',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakePlaybackCore fakeCore;
  late _RecordingWinAudioBridge fakeBridge;

  setUpAll(() {
    fakeCore = _FakePlaybackCore();
    RustLib.initMock(api: fakeCore);
  });

  setUp(() {
    fakeCore.settings.clear();
    fakeCore.imported.clear();
    fakeCore.importedCalls = 0;
    fakeCore.trackFromLinkCalls = 0;
    fakeBridge = _RecordingWinAudioBridge();
    registerWindowsJustAudio(bridge: fakeBridge);
    incognitoOn.value = false;
  });

  group('Pure serialization & clamping helpers', () {
    test('encodeLastPlaybackJson slices max 51 tracks (10 before + current + 40 after) and remaps idx', () {
      final queue = [for (var i = 0; i < 80; i++) _track(i)];

      // Middle of queue: idx=25 -> [15..65] (51 tracks), remapped idx=10.
      final midRaw = encodeLastPlaybackJson(
        queue: queue,
        currentIndex: 25,
        positionMs: 42300,
        isWave: true,
        shuffle: false,
        loopMode: 'all',
      );
      expect(midRaw, isNotNull);
      // Never leak ephemeral proxy URLs or tokens.
      expect(midRaw!, isNot(contains('ephemeral_')));
      expect(midRaw, isNot(contains('127.0.0.1')));
      expect(midRaw, isNot(contains('token=secret')));

      final mid = decodeLastPlaybackJson(midRaw);
      expect(mid, isNotNull);
      expect(mid!.tracks.length, 51);
      expect(mid.index, 10);
      expect(mid.tracks.first.id, 'id_15');
      expect(mid.tracks[mid.index].id, 'id_25');
      expect(mid.tracks.last.id, 'id_65');

      // Start of queue: idx=0 -> [0..40] (41 tracks), remapped idx=0.
      final startDecoded = decodeLastPlaybackJson(encodeLastPlaybackJson(
        queue: queue,
        currentIndex: 0,
        positionMs: 0,
        isWave: false,
        shuffle: true,
        loopMode: 'off',
      ));
      expect(startDecoded!.tracks.length, 41);
      expect(startDecoded.index, 0);
      expect(startDecoded.tracks.first.id, 'id_0');
      expect(startDecoded.tracks.last.id, 'id_40');

      // End of queue: idx=79 -> [69..79] (11 tracks), remapped idx=10.
      final endDecoded = decodeLastPlaybackJson(encodeLastPlaybackJson(
        queue: queue,
        currentIndex: 79,
        positionMs: 12000,
        isWave: false,
        shuffle: false,
        loopMode: 'one',
      ));
      expect(endDecoded!.tracks.length, 11);
      expect(endDecoded.index, 10);
      expect(endDecoded.tracks.first.id, 'id_69');
      expect(endDecoded.tracks[endDecoded.index].id, 'id_79');

      // Empty queue returns null.
      expect(
        encodeLastPlaybackJson(
          queue: const [],
          currentIndex: 0,
          positionMs: 0,
          isWave: false,
          shuffle: false,
          loopMode: 'off',
        ),
        isNull,
      );
    });

    test('JSON encode/decode roundtrip preserves metadata, flags, and loop modes', () {
      final list = [
        _track(1, source: 'youtube', dur: 183.45),
        const Track(
          source: 'soundcloud',
          id: 'https://soundcloud.com/a/b',
          title: 'SC Song',
          artist: 'SC Artist',
          artwork: null,
          durationSec: 245.5,
          url: 'http://127.0.0.1:1/t/sc',
        ),
        _track(3, source: 'local', dur: 99.0),
      ];
      for (final mode in ['off', 'all', 'one']) {
        final raw = encodeLastPlaybackJson(
          queue: list,
          currentIndex: 1,
          positionMs: 55123,
          isWave: mode == 'off',
          shuffle: mode == 'all',
          loopMode: mode,
        );
        expect(raw, isNotNull);
        final map = jsonDecode(raw!) as Map<String, dynamic>;
        expect(map['v'], 1);
        expect(map['idx'], 1);
        expect(map['pos_ms'], 55123);
        expect(map['loop'], mode);

        final decoded = decodeLastPlaybackJson(raw);
        expect(decoded, isNotNull);
        expect(decoded!.index, 1);
        expect(decoded.positionMs, 55123);
        expect(decoded.isWave, mode == 'off');
        expect(decoded.shuffle, mode == 'all');
        expect(decoded.loopMode, mode);
        expect(decoded.tracks.length, 3);
        expect(decoded.tracks[0].source, 'youtube');
        expect(decoded.tracks[0].durationSec, closeTo(183.45, 0.01));
        expect(decoded.tracks[1].artwork, isNull);
        expect(decoded.tracks[2].source, 'local');
      }
    });

    test('clampRestoredPosition handles EOF reset (pos >= dur - 2500) and normal clamping', () {
      // Exact EOF boundary -> reset to 0.
      expect(clampRestoredPosition(177500, 180000), Duration.zero);
      // Past boundary / past duration -> reset to 0.
      expect(clampRestoredPosition(179000, 180000), Duration.zero);
      expect(clampRestoredPosition(210000, 180000), Duration.zero);
      // Very short track (< 2500 ms) -> reset to 0.
      expect(clampRestoredPosition(1000, 2000), Duration.zero);
      // Just before EOF boundary -> preserved.
      expect(
        clampRestoredPosition(177499, 180000),
        const Duration(milliseconds: 177499),
      );
      // Normal mid-track position -> preserved.
      expect(
        clampRestoredPosition(65432, 180000),
        const Duration(milliseconds: 65432),
      );
      // Negative / zero -> 0.
      expect(clampRestoredPosition(-500, 180000), Duration.zero);
      expect(clampRestoredPosition(0, 180000), Duration.zero);
      // Unknown duration -> preserves positive position.
      expect(
        clampRestoredPosition(32000, 0),
        const Duration(milliseconds: 32000),
      );
    });

    test('decodeLastPlaybackJson is resilient to malformed JSON, wrong version, and corrupt entries', () {
      expect(decodeLastPlaybackJson(null), isNull);
      expect(decodeLastPlaybackJson(''), isNull);
      expect(decodeLastPlaybackJson('   '), isNull);
      expect(decodeLastPlaybackJson('{not valid json'), isNull);
      expect(decodeLastPlaybackJson('["array"]'), isNull);
      expect(decodeLastPlaybackJson('{"v": 2, "tracks": [{"s":"youtube","i":"abc"}]}'), isNull);
      expect(decodeLastPlaybackJson('{"v": 1, "tracks": []}'), isNull);
      expect(decodeLastPlaybackJson('{"v": 1, "tracks": "oops"}'), isNull);

      // Corrupt entry before active index shifts idx down safely; invalid loop/pos normalized.
      final partial = jsonEncode({
        'v': 1,
        'idx': 2,
        'pos_ms': -99,
        'wave': 'yes',
        'shuffle': true,
        'loop': 'bogus',
        'tracks': [
          {'s': '', 'i': 'bad_missing_source'},
          'not_a_map',
          {'s': 'youtube', 'i': 'good_1', 't': 'Song 1', 'a': 'Artist 1', 'd': 150},
          {'s': 'youtube', 'i': 'good_2', 't': 'Song 2', 'a': 'Artist 2', 'd': -10},
        ],
      });
      final decoded = decodeLastPlaybackJson(partial);
      expect(decoded, isNotNull);
      expect(decoded!.tracks.length, 2);
      expect(decoded.index, 0);
      expect(decoded.tracks[0].id, 'good_1');
      expect(decoded.tracks[1].durationSec, 0.0);
      expect(decoded.positionMs, 0);
      expect(decoded.isWave, isFalse);
      expect(decoded.shuffle, isTrue);
      expect(decoded.loopMode, 'off');
    });
  });

  group('PolyAudioHandler deferred restore & lazy materialization', () {
    test('restoreLastPlayback restores queue lazily without calling winAudioLoad, and materializes on play()', () async {
      fakeCore.imported.add(
        const Track(
          source: 'local',
          id: 'loc_keep',
          title: 'Local Keep',
          artist: 'Me',
          artwork: null,
          durationSec: 210,
          url: 'file:///music/keep.mp3',
        ),
      );

      // Track 0 is a removed local file -> skipped, shifting active idx 2 -> 1.
      final savedTracks = [
        _track(0, source: 'local', dur: 120),
        _track(1, source: 'local', dur: 210), // id_1 won't match loc_keep
        const Track(
          source: 'local',
          id: 'loc_keep',
          title: 'Local Keep',
          artist: 'Me',
          artwork: null,
          durationSec: 210,
          url: 'file:///old',
        ),
        _track(3, source: 'youtube', dur: 240),
        _track(4, source: 'soundcloud', dur: 195),
      ];
      fakeCore.settings[lastPlaybackSettingKey] = encodeLastPlaybackJson(
        queue: savedTracks,
        currentIndex: 3, // youtube id_3
        positionMs: 73000,
        isWave: true,
        shuffle: false,
        loopMode: 'all',
      )!;

      final handler = PolyAudioHandler();
      await handler.restoreLastPlayback();

      // Zero eager audio loads on startup!
      expect(fakeBridge.loadCalls, isEmpty);
      expect(fakeBridge.playCalls, 0);
      // Single importedTracks() lookup despite multiple local entries.
      expect(fakeCore.importedCalls, 1);

      // Restored queue skipped the two missing local files (idx 3 -> idx 1).
      expect(handler.tracks.length, 3);
      expect(handler.tracks[0].id, 'loc_keep');
      expect(handler.tracks[1].id, 'id_3');
      expect(handler.tracks[1].durationSec, 240.0);
      expect(handler.tracks[2].id, 'id_4');
      expect(handler.current?.id, 'id_3');
      expect(handler.globalIndex, 1);
      expect(handler.isWave, isTrue);

      // PolyPlayerView & audio_service streams reflect restored state accurately.
      expect(handler.player.playing, isFalse);
      expect(handler.player.currentIndex, 1);
      expect(handler.player.position, const Duration(milliseconds: 73000));
      expect(handler.player.duration, const Duration(seconds: 240));
      expect(handler.player.loopMode, LoopMode.all);
      expect(handler.player.hasNext, isTrue);
      expect(handler.player.hasPrevious, isTrue);
      expect(handler.mediaItem.valueOrNull?.title, 'Title 3');
      expect(handler.queue.value.length, 3);
      expect(handler.playbackState.value.playing, isFalse);
      expect(handler.playbackState.value.processingState, AudioProcessingState.idle);
      expect(handler.playbackState.value.updatePosition, const Duration(milliseconds: 73000));
      expect(handler.playbackState.value.queueIndex, 1);

      // Seeking while unloaded updates position lazily without hitting winAudioLoad.
      await handler.seek(const Duration(seconds: 95));
      expect(fakeBridge.loadCalls, isEmpty);
      expect(handler.player.position, const Duration(seconds: 95));

      // Queue edits & repeat cycling while unloaded also stay lazy.
      await handler.cycleRepeat(); // all -> one
      expect(handler.player.loopMode, LoopMode.one);
      await handler.playNext([_track(99, source: 'youtube', dur: 180)]);
      expect(handler.tracks.length, 4);
      expect(handler.tracks[2].id, 'id_99');
      expect(fakeBridge.loadCalls, isEmpty);

      // Concurrent play() calls coalesce into a single materialization at 95s.
      fakeBridge.blockLoad = Completer<void>();
      final f1 = handler.play();
      final f2 = handler.play();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(handler.playbackState.value.processingState, AudioProcessingState.loading);
      expect(fakeBridge.loadCalls.length, 1);
      expect(fakeBridge.loadCalls.single.url, 'http://127.0.0.1:45123/t/youtube/id_3');
      expect(fakeBridge.loadCalls.single.initialPosSec, closeTo(95.0, 0.05));

      fakeBridge.blockLoad!.complete();
      fakeBridge.blockLoad = null;
      await Future.wait([f1, f2]);

      expect(fakeBridge.loadCalls.length, 1);
      expect(fakeBridge.playCalls, 1);
      expect(handler.player.playing, isTrue);
      expect(handler.player.loopMode, LoopMode.one);

      await handler.stop();
    });

    test('materialize failure reverts cleanly to idle so user can retry when back online', () async {
      fakeCore.settings[lastPlaybackSettingKey] = encodeLastPlaybackJson(
        queue: [_track(10, source: 'youtube', dur: 200)],
        currentIndex: 0,
        positionMs: 41000,
        isWave: false,
        shuffle: false,
        loopMode: 'off',
      )!;

      final handler = PolyAudioHandler();
      await handler.restoreLastPlayback();

      // First play attempt fails (offline).
      fakeBridge.failNextLoad = true;
      await handler.play();

      expect(fakeBridge.loadCalls.length, 1);
      expect(fakeBridge.playCalls, 0);
      expect(handler.player.playing, isFalse);
      expect(handler.playbackState.value.processingState, AudioProcessingState.idle);
      expect(handler.player.position, const Duration(milliseconds: 41000));
      expect(handler.current?.id, 'id_10');

      // Retry when online succeeds at the preserved 41s offset!
      await handler.play();
      expect(fakeBridge.loadCalls.length, 2);
      expect(fakeBridge.loadCalls.last.initialPosSec, closeTo(41.0, 0.05));
      expect(fakeBridge.playCalls, 1);
      expect(handler.player.playing, isTrue);

      await handler.stop();
    });

    test('flushPlaybackState, incognito/room guards, and clearLastPlayback work cleanly', () async {
      final handler = PolyAudioHandler();
      await handler.playList([_track(1), _track(2)], 0);
      await handler.seek(const Duration(seconds: 30));
      await handler.flushPlaybackState();

      final saved1 = decodeLastPlaybackJson(fakeCore.settings[lastPlaybackSettingKey]);
      expect(saved1, isNotNull);
      expect(saved1!.tracks.length, 2);
      expect(saved1.positionMs, closeTo(30000, 1000));

      // Incognito suppresses saving new position.
      incognitoOn.value = true;
      await handler.seek(const Duration(seconds: 80));
      await handler.flushPlaybackState();
      final savedIncog = decodeLastPlaybackJson(fakeCore.settings[lastPlaybackSettingKey]);
      expect(savedIncog!.positionMs, closeTo(30000, 1000));
      incognitoOn.value = false;

      // Active Listen Together room suppresses saving.
      handler.room = _DummyRoomLink();
      await handler.seek(const Duration(seconds: 100));
      await handler.flushPlaybackState();
      final savedRoom = decodeLastPlaybackJson(fakeCore.settings[lastPlaybackSettingKey]);
      expect(savedRoom!.positionMs, closeTo(30000, 1000));
      handler.room = null;

      // clearLastPlayback wipes setting and in-memory state.
      await handler.clearLastPlayback();
      expect(fakeCore.settings[lastPlaybackSettingKey], '');
      expect(handler.tracks, isEmpty);
      expect(handler.current, isNull);
      expect(handler.mediaItem.valueOrNull, isNull);
    });

    test('skipping active deleted local track resets restored position to zero', () async {
      fakeCore.settings[lastPlaybackSettingKey] = encodeLastPlaybackJson(
        queue: [
          _track(0, source: 'local', dur: 200), // missing -> skipped!
          _track(1, source: 'youtube', dur: 180),
        ],
        currentIndex: 0,
        positionMs: 60000,
        isWave: false,
        shuffle: false,
        loopMode: 'off',
      )!;

      final handler = PolyAudioHandler();
      await handler.restoreLastPlayback();

      expect(handler.tracks.length, 1);
      expect(handler.current?.id, 'id_1');
      expect(handler.player.position, Duration.zero);
    });

    test('unloaded skip/shuffle/queue/wave/stop/syncRemoteQueue stay consistent without premature load', () async {
      fakeCore.settings[lastPlaybackSettingKey] = encodeLastPlaybackJson(
        queue: [_track(0), _track(1), _track(2), _track(3)],
        currentIndex: 1,
        positionMs: 12000,
        isWave: true,
        shuffle: false,
        loopMode: 'off',
      )!;

      final handler = PolyAudioHandler();
      await handler.restoreLastPlayback();

      // skipToPrevious at >3s rewinds current track to 0 without changing index.
      await handler.skipToPrevious();
      expect(handler.player.currentIndex, 1);
      expect(handler.player.position, Duration.zero);

      // skipToPrevious at 0s moves to previous track.
      await handler.skipToPrevious();
      expect(handler.player.currentIndex, 0);
      expect(handler.current?.id, 'id_0');

      // skipToNext moves forward; skipToQueueItem jumps directly.
      await handler.skipToNext();
      expect(handler.player.currentIndex, 1);
      await handler.skipToQueueItem(2);
      expect(handler.player.currentIndex, 2);
      expect(handler.current?.id, 'id_2');

      // PolyPlayerView.seek with index & position works lazily.
      await handler.player.seek(const Duration(seconds: 25), index: 1);
      expect(handler.player.currentIndex, 1);
      expect(handler.player.position, const Duration(seconds: 25));

      // addToQueue, removeUpcomingWhere, toggleShuffle, rebuildWaveQueue, stop stay unloaded.
      await handler.addToQueue([_track(50)]);
      expect(handler.tracks.any((t) => t.id == 'id_50'), isTrue);
      await handler.removeUpcomingWhere((t) => t.id == 'id_3');
      expect(handler.tracks.any((t) => t.id == 'id_3'), isFalse);
      await handler.toggleShuffle();
      expect(handler.shuffleOn.value, isTrue);
      await handler.rebuildWaveQueue(() async => [_track(60), _track(61)]);
      expect(handler.tracks.any((t) => t.id == 'id_60'), isTrue);
      await handler.stop();
      expect(handler.player.position, Duration.zero);

      // None of the above ever touched winAudioLoad!
      expect(fakeBridge.loadCalls, isEmpty);

      // syncRemoteQueue transitions cleanly out of unloaded state via playList.
      await handler.syncRemoteQueue([_track(1), _track(70)], 0);
      expect(fakeBridge.loadCalls.length, 1);
      expect(handler.current?.id, 'id_1');
      expect(handler.tracks.length, 2);

      await handler.stop();
    });
  });
}
