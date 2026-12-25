import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/i18n.dart';
import 'package:poly_music/import_page.dart';
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/src/rust/api/import.dart';
import 'package:poly_music/src/rust/api/library.dart' show PlaylistInfo;
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/web_core.dart';

Track _trk(
  String id,
  String title, {
  String source = 'youtube',
  String artist = 'Artist',
  String? artwork,
  double durationSec = 200.0,
}) =>
    Track(
      source: source,
      id: id,
      title: title,
      artist: artist,
      artwork: artwork,
      durationSec: durationSec,
      url: 'http://127.0.0.1/stream/$source/$id',
    );

class _RescueFakeCore extends WebRustCore {
  final Map<String, String> settings = {};
  final List<Track> favs = [];
  final List<PlaylistInfo> pls = [];
  ImportJob? currentJob;
  ImportList? nextFetchList;
  ImportList? lastStartedList;
  void Function(ImportList list, String name, bool like)? onImportStart;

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
  Future<List<Track>> crateApiLibraryFavorites() async => List<Track>.of(favs);

  @override
  Future<void> crateApiLibraryLikeTracks({required List<Track> tracks}) async {
    for (final t in tracks) {
      if (!favs.any((x) => x.source == t.source && x.id == t.id)) {
        favs.add(t);
      }
    }
  }

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async =>
      List<PlaylistInfo>.of(pls);

  @override
  Future<void> crateApiLibraryAddTracksToPlaylist({
    required String id,
    required List<Track> tracks,
  }) async {
    // Mirror real Rust `add_tracks_to_playlist` (library.rs:948) which prepends!
    final idx = pls.indexWhere((p) => p.id == id);
    if (idx < 0) return;
    final existing = pls[idx].tracks;
    final prepended = <Track>[];
    for (final t in tracks) {
      if (!existing.any((x) => x.source == t.source && x.id == t.id) &&
          !prepended.any((x) => x.source == t.source && x.id == t.id)) {
        prepended.add(t);
      }
    }
    pls[idx] = PlaylistInfo(
      id: pls[idx].id,
      name: pls[idx].name,
      tracks: [...prepended, ...existing],
    );
  }

  @override
  Future<void> crateApiLibraryReorderPlaylistTracks({
    required String id,
    required List<Track> tracks,
  }) async {
    final idx = pls.indexWhere((p) => p.id == id);
    if (idx < 0) return;
    pls[idx] = PlaylistInfo(
      id: pls[idx].id,
      name: pls[idx].name,
      tracks: List<Track>.of(tracks),
    );
  }

  @override
  Future<void> crateApiLibraryReorderFavorites({
    required List<Track> tracks,
  }) async {
    favs
      ..clear()
      ..addAll(tracks);
  }

  @override
  Future<Track> crateApiCoreTrackFromLink({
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
        url: 'http://127.0.0.1/stream/$source/$id',
      );

  @override
  Future<ImportList> crateApiImportImportFetch({required String link}) async =>
      nextFetchList!;

  @override
  Future<void> crateApiImportImportStart({
    required ImportList list,
    required String name,
    required bool like,
  }) async {
    lastStartedList = list;
    onImportStart?.call(list, name, like);
  }

  @override
  Future<ImportJob?> crateApiImportImportStatus() async => currentJob;

  @override
  Future<void> crateApiImportImportClear() async {
    currentJob = null;
  }

  void reset() {
    settings.clear();
    favs.clear();
    pls.clear();
    currentJob = null;
    nextFetchList = null;
    lastStartedList = null;
    onImportStart = null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final fake = _RescueFakeCore();

  setUpAll(() {
    RustLib.initMock(api: fake);
  });

  setUp(() {
    appLang.value = 'ru';
    fake.reset();
    debugImportRescueOverride = null;
    debugServerImportFetchOverride = null;
    resetImportRescueCacheForTest();
  });

  tearDown(() {
    debugImportRescueOverride = null;
    debugServerImportFetchOverride = null;
    resetImportRescueCacheForTest();
  });

  test('buildRescueEntries maps parsed ImportItems and falls back to splitting labels', () {
    final entries = buildRescueEntries(
      notFound: const [
        'Скриптонит — Космос',
        'Unknown Artist — Fallback Song',
        'Standalone Title',
      ],
      failed: const [
        '\$uicideboy\$ — Kill Yourself Pt. 2',
      ],
      sourceItems: const [
        ImportItem(
          title: 'Космос',
          artist: 'Скриптонит',
          durationSec: 214.0,
          track: null,
        ),
      ],
    );

    expect(entries.length, 4);
    expect(entries[0].artist, 'Скриптонит');
    expect(entries[0].title, 'Космос');
    expect(entries[0].durationSec, 214.0);
    expect(entries[0].fromFailed, isFalse);

    expect(entries[1].artist, 'Unknown Artist');
    expect(entries[1].title, 'Fallback Song');
    expect(entries[1].durationSec, 0.0);

    expect(entries[2].artist, '');
    expect(entries[2].title, 'Standalone Title');

    expect(entries[3].artist, '\$uicideboy\$');
    expect(entries[3].title, 'Kill Yourself Pt. 2');
    expect(entries[3].fromFailed, isTrue);
  });

  test('mergeRescuedTracksInSourceOrder splices Spotify rescued tracks into exact native positions', () {
    // Reproduces the FLOWER BOY bug: tracks #1 (Loser) and #3 (On the Flip of a Coin)
    // failed locally and were rescued by server. They MUST land at indices 1 & 3, NOT at #0..#1!
    const sourceItems = <ImportItem>[
      ImportItem(title: 'Lovers Rock', artist: 'TV Girl', durationSec: 213, track: null),
      ImportItem(title: 'Loser', artist: 'Tame Impala', durationSec: 223, track: null),
      ImportItem(title: 'Washing Machine Heart', artist: 'Mitski', durationSec: 128, track: null),
      ImportItem(title: 'On the Flip of a Coin', artist: 'The Streets', durationSec: 226, track: null),
      ImportItem(title: 'Another Love', artist: 'Tom Odell', durationSec: 244, track: null),
    ];
    final entries = buildRescueEntries(
      notFound: const ['Tame Impala — Loser', 'The Streets — On the Flip of a Coin'],
      failed: const [],
      sourceItems: sourceItems,
    );
    expect(entries.map((e) => e.sourceIndex).toList(), [1, 3]);

    final savedByPrimaryPass = <Track>[
      _trk('sc_0', 'Lovers Rock', source: 'soundcloud', artist: 'TV Girl'),
      _trk('yt_2', 'Washing Machine Heart', artist: 'Mitski'),
      _trk('sc_4', 'Another Love', source: 'soundcloud', artist: 'Tom Odell'),
    ];
    final merged = mergeRescuedTracksInSourceOrder(
      savedTracks: savedByPrimaryPass,
      rescuedBySourceIndex: {
        1: _trk('yt_1', 'Loser', artist: 'Tame Impala'),
        3: _trk('yt_3', 'On the Flip of a Coin', artist: 'The Streets'),
      },
      unindexedRescued: const [],
      sourceItems: sourceItems,
      missingSourceIndices: const {1, 3},
    );

    expect(
      merged.map((t) => t.id).toList(),
      ['sc_0', 'yt_1', 'yt_2', 'yt_3', 'sc_4'],
    );
  });

  testWidgets('ImportPage rescues missing tracks once, updates playlist and summary counts', (tester) async {
    final initialTrack = _trk('yt_init', 'Already Found', artist: 'Artist A');
    fake.pls.add(
      PlaylistInfo(
        id: 'pl_rescue_1',
        name: 'My Mix',
        tracks: [initialTrack],
      ),
    );
    fake.currentJob = const ImportJob(
      running: false,
      cancelled: false,
      name: 'My Mix',
      playlistId: 'pl_rescue_1',
      total: 3,
      done: 3,
      found: 1,
      notFound: ['Скриптонит — Космос', 'Ghost — Truly Missing'],
      failed: [],
      waiting: false,
    );

    final rescueGate = Completer<List<Map<String, dynamic>>>();
    var rescueCalls = 0;
    debugImportRescueOverride = (items) {
      rescueCalls++;
      expect(items.length, 2);
      expect(items[0]['artist'], 'Скриптонит');
      expect(items[0]['title'], 'Космос');
      return rescueGate.future;
    };

    await tester.pumpWidget(
      const MaterialApp(
        home: ImportPage(),
      ),
    );
    await tester.pump();
    await tester.pump();

    // During step 3 rescue pass, clean monochrome Flow status text is visible.
    expect(find.text('Добираем оставшиеся треки через сервер…'), findsOneWidget);
    expect(rescueCalls, 1);

    rescueGate.complete([
      {
        'index': 0,
        'source': 'youtube',
        'id': 'yt_rescued_1',
        'title': 'Космос',
        'artist': 'Skryptonite',
        'artwork': null,
        'duration_sec': 214.0,
      },
    ]);

    await tester.pumpAndSettle();

    // Playlist now contains initial track + rescued track with preserved duration.
    expect(fake.pls.first.tracks.length, 2);
    final rescued = fake.pls.first.tracks.firstWhere((t) => t.id == 'yt_rescued_1');
    expect(rescued.durationSec, 214.0);
    expect(rescued.url, 'http://127.0.0.1/stream/youtube/yt_rescued_1');

    // Summary shows 2 transferred and only 1 remaining missing track.
    expect(find.text('Перенесено: 2'), findsOneWidget);
    expect(find.text('Не найдено: 1'), findsOneWidget);
    expect(find.text('Перенесённые треки (2)'), findsOneWidget);
    expect(find.text('Не удалось найти (1)'), findsOneWidget);

    // Re-mounting ImportPage for the same finished job must NOT trigger rescue again.
    await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
    await tester.pump();
    await tester.pumpWidget(const MaterialApp(home: ImportPage()));
    await tester.pumpAndSettle();
    expect(rescueCalls, 1);
  });

  testWidgets('ImportPage clears missing section completely when server rescues all tracks', (tester) async {
    fake.pls.add(
      const PlaylistInfo(
        id: 'pl_rescue_all',
        name: 'Full Rescue',
        tracks: [],
      ),
    );
    fake.currentJob = const ImportJob(
      running: false,
      cancelled: false,
      name: 'Full Rescue',
      playlistId: 'pl_rescue_all',
      total: 1,
      done: 1,
      found: 0,
      notFound: ['MORGENSHTERN — Cadillac'],
      failed: [],
      waiting: false,
    );

    debugImportRescueOverride = (items) async => [
          {
            'index': 0,
            'source': 'soundcloud',
            'id': 'https://soundcloud.com/m/cadillac',
            'title': 'Cadillac',
            'artist': 'Моргенштерн',
            'artwork': null,
            'duration_sec': 177.0,
          },
        ];

    await tester.pumpWidget(const MaterialApp(home: ImportPage()));
    await tester.pumpAndSettle();

    expect(fake.pls.first.tracks.length, 1);
    expect(find.text('Перенесено: 1'), findsOneWidget);
    expect(find.textContaining('Не найдено:'), findsNothing);
    expect(find.textContaining('Не удалось найти'), findsNothing);
  });

  test('buildRescueEntries carries Spotify sourceTrack while Yandex/VK/Apple keep null', () {
    final spTrack = _trk(
      '4cOdK2wGLETKBW3PvgPWqT',
      'Never Gonna Give You Up',
      source: 'spotify',
      artist: 'Rick Astley',
      durationSec: 213.5,
    );
    final entries = buildRescueEntries(
      notFound: const [
        'Rick Astley — Never Gonna Give You Up',
        'Скриптонит — Космос',
      ],
      failed: const [],
      sourceItems: [
        ImportItem(
          title: 'Never Gonna Give You Up',
          artist: 'Rick Astley',
          durationSec: 213.5,
          track: spTrack,
        ),
        const ImportItem(
          title: 'Космос',
          artist: 'Скриптонит',
          durationSec: 214.0,
          track: null,
        ),
      ],
    );

    expect(entries.length, 2);
    expect(entries[0].sourceIndex, 0);
    expect(entries[0].sourceTrack, isNotNull);
    expect(entries[0].sourceTrack!.source, 'spotify');
    expect(entries[0].sourceTrack!.id, '4cOdK2wGLETKBW3PvgPWqT');

    expect(entries[1].sourceIndex, 1);
    expect(entries[1].sourceTrack, isNull);
  });

  testWidgets('Server Rescue preserves Spotify identity, artwork, duration and exact sourceIndex while non-native platforms stay unchanged', (tester) async {
    final sp0 = _trk(
      '11dFghVXANMlKmJXsNCbNl',
      'Lovers Rock',
      source: 'spotify',
      artist: 'TV Girl',
      artwork: 'https://image-cdn-ak.spotifycdn.com/image/sp0',
      durationSec: 213.0,
    );
    final sp1Missing = _trk(
      '4cOdK2wGLETKBW3PvgPWqT',
      'Loser',
      source: 'spotify',
      artist: 'Tame Impala',
      artwork: null,
      durationSec: 223.4,
    );
    final sp2 = _trk(
      '6K4t31amVTZDgR3sKmwUJJ',
      'Washing Machine Heart',
      source: 'spotify',
      artist: 'Mitski',
      artwork: 'https://image-cdn-ak.spotifycdn.com/image/sp2',
      durationSec: 128.0,
    );

    fake.nextFetchList = ImportList(
      service: 'spotify',
      name: 'Spotify Indie',
      items: [
        ImportItem(title: sp0.title, artist: sp0.artist, durationSec: sp0.durationSec, track: sp0),
        ImportItem(title: sp1Missing.title, artist: sp1Missing.artist, durationSec: sp1Missing.durationSec, track: sp1Missing),
        ImportItem(title: sp2.title, artist: sp2.artist, durationSec: sp2.durationSec, track: sp2),
      ],
    );

    fake.onImportStart = (list, name, like) {
      fake.pls.add(
        PlaylistInfo(
          id: 'pl_sp_rescue',
          name: name,
          tracks: [sp0, sp2],
        ),
      );
      fake.currentJob = ImportJob(
        running: false,
        cancelled: false,
        name: name,
        playlistId: 'pl_sp_rescue',
        total: 3,
        done: 3,
        found: 2,
        notFound: const ['Tame Impala — Loser'],
        failed: const [],
        waiting: false,
      );
    };

    debugImportRescueOverride = (items) async {
      expect(items.length, 1);
      expect(items.first['artist'], 'Tame Impala');
      expect(items.first['title'], 'Loser');
      return [
        {
          'index': 0,
          'source': 'youtube',
          'id': 'dQw4w9WgXcQ',
          'title': 'Loser (Official Audio)',
          'artist': 'Tame Impala - Topic',
          'artwork': 'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg',
          'duration_sec': 224.0,
        },
      ];
    };

    await tester.pumpWidget(const MaterialApp(home: ImportPage()));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byType(TextField).first,
      'https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M',
    );
    await tester.pump();
    await tester.tap(find.text('Найти'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Перенести'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pumpAndSettle();

    final saved = fake.pls.firstWhere((p) => p.id == 'pl_sp_rescue').tracks;
    expect(saved.length, 3);
    // Exact source order preserved: index 0 -> index 1 (rescued) -> index 2!
    expect(saved.map((t) => t.id).toList(), [
      '11dFghVXANMlKmJXsNCbNl',
      '4cOdK2wGLETKBW3PvgPWqT',
      '6K4t31amVTZDgR3sKmwUJJ',
    ]);
    final rescuedSp = saved[1];
    expect(rescuedSp.source, 'spotify');
    expect(rescuedSp.id, '4cOdK2wGLETKBW3PvgPWqT');
    expect(rescuedSp.title, 'Loser');
    expect(rescuedSp.artist, 'Tame Impala');
    expect(rescuedSp.artwork, 'https://i.ytimg.com/vi/dQw4w9WgXcQ/hqdefault.jpg');
    expect(rescuedSp.durationSec, closeTo(223.4, 0.01));
    expect(rescuedSp.url, 'http://127.0.0.1/stream/spotify/4cOdK2wGLETKBW3PvgPWqT');
  });

  testWidgets('Plain-text import promotes service to selected native tab (spotify/youtube/soundcloud)', (tester) async {
    fake.nextFetchList = const ImportList(
      service: 'text',
      name: 'Импорт из списка',
      items: [
        ImportItem(title: 'Bohemian Rhapsody', artist: 'Queen', durationSec: 0, track: null),
      ],
    );
    fake.onImportStart = (list, name, like) {
      fake.pls.add(PlaylistInfo(id: 'pl_txt_sp', name: name, tracks: const []));
      fake.currentJob = ImportJob(
        running: false,
        cancelled: false,
        name: name,
        playlistId: 'pl_txt_sp',
        total: 1,
        done: 1,
        found: 1,
        notFound: const [],
        failed: const [],
        waiting: false,
      );
    };

    await tester.pumpWidget(const MaterialApp(home: ImportPage()));
    await tester.pumpAndSettle();

    // Select Spotify tab before fetching a plain-text list.
    await tester.tap(find.text('Spotify'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, 'Queen — Bohemian Rhapsody');
    await tester.pump();
    await tester.tap(find.text('Найти'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Перенести'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pumpAndSettle();

    expect(fake.lastStartedList, isNotNull);
    expect(fake.lastStartedList!.service, 'spotify');
  });

  test('Symbolic and Zalgo titles stay distinct in normalizeTrackDedupKey and deduplicateImportItems', () {
    final k1 = normalizeTrackDedupKey('HentaiXtreme, Rory in early 20s', '^_^');
    final k2 = normalizeTrackDedupKey('HentaiXtreme, Rory in early 20s', '=)');
    expect(k1, isNotEmpty);
    expect(k2, isNotEmpty);
    expect(k1, isNot(equals(k2)));

    final z1 = normalizeTrackDedupKey('rukiawaa', '̵̷̨̡̢̢̛͖̪̰');
    final z2 = normalizeTrackDedupKey('rukiawaa', '༒⊛ໃཤྴໂꦿ');
    expect(z1, isNotEmpty);
    expect(z2, isNotEmpty);
    expect(z1, isNot(equals(z2)));

    final dedup = deduplicateImportItems(
      items: const [
        ImportItem(title: '^_^', artist: 'HentaiXtreme, Rory in early 20s', durationSec: 216.8, track: null),
        ImportItem(title: '=)', artist: 'HentaiXtreme, Rory in early 20s', durationSec: 120.0, track: null),
        ImportItem(title: '̵̷̨̡̢̢̛͖̪̰', artist: 'rukiawaa', durationSec: 215.7, track: null),
        ImportItem(title: '༒⊛ໃཤྴໂꦿ', artist: 'rukiawaa', durationSec: 268.0, track: null),
      ],
      existingTracks: const [],
    );
    expect(dedup.items.length, 4);
    expect(dedup.skippedDuplicates, 0);
  });

  testWidgets('Spotify playlist <= 100 local cap transparently upgrades via server fetch', (tester) async {
    final localItems = List.generate(
      100,
      (i) => ImportItem(
        title: 'Track $i',
        artist: 'Artist $i',
        durationSec: 180.0,
        track: null,
      ),
    );
    fake.nextFetchList = ImportList(
      service: 'spotify',
      name: 'Big Playlist',
      items: localItems,
    );
    expect(shouldTrySpotifyServerUpgrade('https://open.spotify.com/playlist/6RjdrhNRX374fFJoPRKfRJ', fake.nextFetchList!), isTrue);
    expect(shouldTrySpotifyServerUpgrade('https://open.spotify.com/track/1g8u5MTX5ojGxovGP2kXQ6', fake.nextFetchList!), isFalse);

    var serverCalled = false;
    debugServerImportFetchOverride = (link) async {
      serverCalled = true;
      return {
        'service': 'spotify',
        'name': 'Big Playlist Full',
        'items': List.generate(
          150,
          (i) => {
            'title': 'Track $i',
            'artist': 'Artist $i',
            'duration_sec': 180.0,
            'track': null,
          },
        ),
      };
    };

    fake.onImportStart = (list, name, like) {
      fake.pls.add(PlaylistInfo(id: 'pl_big', name: name, tracks: const []));
      fake.currentJob = ImportJob(
        running: false,
        cancelled: false,
        name: name,
        playlistId: 'pl_big',
        total: list.items.length,
        done: list.items.length,
        found: list.items.length,
        notFound: const [],
        failed: const [],
        waiting: false,
      );
    };

    await tester.pumpWidget(const MaterialApp(home: ImportPage()));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byType(TextField).first,
      'https://open.spotify.com/playlist/6RjdrhNRX374fFJoPRKfRJ',
    );
    await tester.pump();
    await tester.tap(find.text('Найти'));
    await tester.pumpAndSettle();

    expect(serverCalled, isTrue);
    await tester.tap(find.text('Перенести'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 700));
    await tester.pumpAndSettle();

    expect(fake.lastStartedList, isNotNull);
    expect(fake.lastStartedList!.items.length, 150);
  });
}
