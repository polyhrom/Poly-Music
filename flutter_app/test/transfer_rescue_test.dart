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
  double durationSec = 200.0,
}) =>
    Track(
      source: source,
      id: id,
      title: title,
      artist: artist,
      artwork: null,
      durationSec: durationSec,
      url: 'http://127.0.0.1/stream/$source/$id',
    );

class _RescueFakeCore extends WebRustCore {
  final Map<String, String> settings = {};
  final List<Track> favs = [];
  final List<PlaylistInfo> pls = [];
  ImportJob? currentJob;
  ImportList? nextFetchList;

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
    final idx = pls.indexWhere((p) => p.id == id);
    if (idx < 0) return;
    final cur = List<Track>.of(pls[idx].tracks);
    for (final t in tracks) {
      if (!cur.any((x) => x.source == t.source && x.id == t.id)) {
        cur.add(t);
      }
    }
    pls[idx] = PlaylistInfo(
      id: pls[idx].id,
      name: pls[idx].name,
      tracks: cur,
    );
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
    resetImportRescueCacheForTest();
  });

  tearDown(() {
    debugImportRescueOverride = null;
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
}
