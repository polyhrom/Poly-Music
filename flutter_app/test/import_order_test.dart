import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/import_page.dart';
import 'package:poly_music/library_page.dart' show playlistsVersion;
import 'package:poly_music/player_extras.dart' show favoritesVersion;
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/src/rust/api/import.dart';
import 'package:poly_music/src/rust/api/library.dart' show PlaylistInfo;
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/web_core.dart';

Track _track(
  String id,
  String title, {
  String source = 'youtube',
  String artist = 'Artist',
}) =>
    Track(
      source: source,
      id: id,
      title: title,
      artist: artist,
      durationSec: 180.0,
      url: '',
    );

/// Pure in-memory test double for [ImportPage] widget tests (avoids platform
/// channels such as `FlutterSecureStorage` inside `FakeAsync`). Models the
/// exact SQLite `ORDER BY added_at DESC` favorites semantics with monotonic
/// timestamps + source-order playlist appending used by the Rust core.
class _FakeImportCore extends WebRustCore {
  final Map<String, String> _settings = {};
  final List<({Track track, int addedAtMicros})> _favRows = [];
  final List<PlaylistInfo> _playlists = [];
  int _clockMicros = 1_000_000;
  int _nextPlaylistId = 1;

  ImportList? nextFetchList;
  ImportList? lastStartedList;
  String? lastStartedName;
  bool? lastStartedLike;
  ImportJob? currentJob;

  int _nextBaseMicros() {
    var maxExisting = _clockMicros;
    for (final row in _favRows) {
      if (row.addedAtMicros > maxExisting) {
        maxExisting = row.addedAtMicros;
      }
    }
    _clockMicros = maxExisting + 1;
    return _clockMicros;
  }

  void _insertFavoriteAt(Track t, int micros) {
    final exists = _favRows.any(
      (r) => r.track.source == t.source && r.track.id == t.id,
    );
    if (!exists) {
      _favRows.add((track: t, addedAtMicros: micros));
    }
  }

  @override
  Future<String?> crateApiLibraryGetSetting({required String key}) async =>
      _settings[key];

  @override
  Future<void> crateApiLibrarySetSetting({
    required String key,
    required String value,
  }) async {
    _settings[key] = value;
  }

  @override
  Future<List<Track>> crateApiLibraryFavorites() async {
    final sorted = List.of(_favRows)
      ..sort((a, b) => b.addedAtMicros.compareTo(a.addedAtMicros));
    return [for (final r in sorted) r.track];
  }

  @override
  Future<bool> crateApiLibraryToggleFavorite({required Track track}) async {
    final idx = _favRows.indexWhere(
      (r) => r.track.source == track.source && r.track.id == track.id,
    );
    if (idx >= 0) {
      _favRows.removeAt(idx);
      return false;
    }
    _insertFavoriteAt(track, _nextBaseMicros());
    return true;
  }

  @override
  Future<void> crateApiLibraryLikeTracks({required List<Track> tracks}) async {
    if (tracks.isEmpty) return;
    final floor = _nextBaseMicros();
    final top = floor + (tracks.length - 1);
    for (var i = 0; i < tracks.length; i++) {
      _insertFavoriteAt(tracks[i], top - i);
    }
    _clockMicros = top;
  }

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async =>
      List<PlaylistInfo>.of(_playlists);

  @override
  Future<PlaylistInfo> crateApiLibraryCreatePlaylist({
    required String name,
  }) async {
    final pl = PlaylistInfo(
      id: 'pl_${_nextPlaylistId++}',
      name: name.trim(),
      tracks: const [],
    );
    _playlists.add(pl);
    return pl;
  }

  @override
  Future<void> crateApiLibraryAddTracksToPlaylist({
    required String id,
    required List<Track> tracks,
  }) async {
    final idx = _playlists.indexWhere((p) => p.id == id);
    if (idx < 0) return;
    final existing = List<Track>.of(_playlists[idx].tracks);
    final prepended = <Track>[];
    for (final t in tracks) {
      final dup = existing.any((x) => x.source == t.source && x.id == t.id) ||
          prepended.any((x) => x.source == t.source && x.id == t.id);
      if (!dup) prepended.add(t);
    }
    _playlists[idx] = PlaylistInfo(
      id: _playlists[idx].id,
      name: _playlists[idx].name,
      tracks: [...prepended, ...existing],
    );
  }

  @override
  Future<ImportList> crateApiImportImportFetch({required String link}) async {
    final list = nextFetchList;
    if (list == null) {
      throw Exception('No mock list configured');
    }
    return list;
  }

  @override
  Future<void> crateApiImportImportStart({
    required ImportList list,
    required String name,
    required bool like,
  }) async {
    lastStartedList = list;
    lastStartedName = name;
    lastStartedLike = like;

    final pl = await crateApiLibraryCreatePlaylist(
      name: name.isEmpty ? list.name : name,
    );
    final resolved = <Track>[
      for (var i = 0; i < list.items.length; i++)
        list.items[i].track ??
            _track('matched_$i', list.items[i].title, artist: list.items[i].artist),
    ];

    // Append in multi-batch chunks (size 2) to mirror Rust `run()` batching.
    final plIdx = _playlists.indexWhere((p) => p.id == pl.id);
    final anchorTop = like && resolved.isNotEmpty
        ? _nextBaseMicros() + (resolved.length - 1)
        : 0;
    if (like && resolved.isNotEmpty) {
      _clockMicros = anchorTop;
    }

    final acc = <Track>[];
    for (var start = 0; start < resolved.length; start += 2) {
      final end = (start + 2).clamp(0, resolved.length);
      for (var i = start; i < end; i++) {
        acc.add(resolved[i]);
        if (like) {
          _insertFavoriteAt(resolved[i], anchorTop - i);
        }
      }
      if (plIdx >= 0) {
        _playlists[plIdx] = PlaylistInfo(
          id: _playlists[plIdx].id,
          name: _playlists[plIdx].name,
          tracks: List<Track>.of(acc),
        );
      }
    }

    currentJob = ImportJob(
      running: false,
      cancelled: false,
      name: pl.name,
      playlistId: pl.id,
      total: list.items.length,
      done: list.items.length,
      found: resolved.length,
      notFound: const [],
      failed: const [],
      waiting: false,
    );
  }

  @override
  Future<ImportJob?> crateApiImportImportStatus() async => currentJob;

  @override
  Future<void> crateApiImportImportClear() async {
    currentJob = null;
  }

  void reset() {
    _settings.clear();
    _favRows.clear();
    _playlists.clear();
    _clockMicros = 1_000_000;
    _nextPlaylistId = 1;
    nextFetchList = null;
    lastStartedList = null;
    lastStartedName = null;
    lastStartedLike = null;
    currentJob = null;
  }
}

void main() {
  late _FakeImportCore fakeCore;

  setUpAll(() {
    fakeCore = _FakeImportCore();
    RustLib.initMock(api: fakeCore);
  });

  setUp(() {
    fakeCore.reset();
  });

  group('Ticket #33: Yandex Music & cross-service import track ordering', () {
    test(
      'parseServerImportList preserves exact [Newest, Middle, Oldest] order from Yandex',
      () {
        final parsed = parseServerImportList({
          'service': 'yandex',
          'name': 'Мне нравится',
          'items': [
            {'title': 'Newest Liked', 'artist': 'Artist 1', 'duration_sec': 180},
            {'title': 'Middle Liked', 'artist': 'Artist 2', 'duration_sec': 200},
            {'title': 'Oldest Liked', 'artist': 'Artist 3', 'duration_sec': 220},
          ],
        });

        expect(parsed.service, 'yandex');
        expect(parsed.name, 'Мне нравится');
        expect(
          parsed.items.map((it) => it.title).toList(),
          ['Newest Liked', 'Middle Liked', 'Oldest Liked'],
        );
      },
    );

    test(
      'likeTracks preserves [Newest, Middle, Oldest] at top of Favorites above pre-existing likes',
      () async {
        final existing = _track('existing_old', 'Existing Old');
        await fakeCore.crateApiLibraryToggleFavorite(track: existing);

        final newest = _track('ym_newest', 'Newest');
        final middle = _track('ym_middle', 'Middle');
        final oldest = _track('ym_oldest', 'Oldest');

        await fakeCore.crateApiLibraryLikeTracks(tracks: [newest, middle, oldest]);

        final favs = await fakeCore.crateApiLibraryFavorites();
        expect(
          favs.map((t) => t.id).toList(),
          ['ym_newest', 'ym_middle', 'ym_oldest', 'existing_old'],
        );
      },
    );

    test(
      'addTracksToPlaylist preserves exact [Track1, Track2, Track3] order',
      () async {
        final pl = await fakeCore.crateApiLibraryCreatePlaylist(name: 'My Playlist');
        final t1 = _track('t1', 'Track 1');
        final t2 = _track('t2', 'Track 2');
        final t3 = _track('t3', 'Track 3');

        await fakeCore.crateApiLibraryAddTracksToPlaylist(
          id: pl.id,
          tracks: [t1, t2, t3],
        );

        final playlists = await fakeCore.crateApiLibraryPlaylists();
        final saved = playlists.firstWhere((p) => p.id == pl.id);
        expect(saved.tracks.map((t) => t.id).toList(), ['t1', 't2', 't3']);
      },
    );

    testWidgets(
      'ImportPage importing Yandex Likes into Favorites & Playlist preserves exact order',
      (tester) async {
        final existing = _track('pre_existing', 'Pre-Existing Favorite');
        await fakeCore.crateApiLibraryToggleFavorite(track: existing);

        fakeCore.nextFetchList = ImportList(
          service: 'yandex',
          name: 'Мне нравится',
          items: [
            ImportItem(
              title: 'Newest',
              artist: 'Artist 1',
              durationSec: 185,
              track: _track('y_newest', 'Newest', artist: 'Artist 1'),
            ),
            ImportItem(
              title: 'Middle',
              artist: 'Artist 2',
              durationSec: 195,
              track: _track('y_middle', 'Middle', artist: 'Artist 2'),
            ),
            ImportItem(
              title: 'Oldest',
              artist: 'Artist 3',
              durationSec: 205,
              track: _track('y_oldest', 'Oldest', artist: 'Artist 3'),
            ),
          ],
        );

        final favVerBefore = favoritesVersion.value;
        final plVerBefore = playlistsVersion.value;

        await tester.pumpWidget(
          const MaterialApp(home: ImportPage()),
        );
        await tester.pump();

        // Enter Yandex Music likes link and tap "Найти"
        await tester.enterText(
          find.byType(TextField).first,
          'https://music.yandex.ru/users/demo/playlists/3',
        );
        await tester.pump();
        await tester.tap(find.text('Найти'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // Enable "Ещё и в Любимое" toggle on preview step
        final rowFinder = find.ancestor(
          of: find.text('Ещё и в Любимое'),
          matching: find.byType(Row),
        );
        final switchFinder = find.descendant(
          of: rowFinder,
          matching: find.byType(GestureDetector),
        );
        expect(switchFinder, findsWidgets);
        await tester.tap(switchFinder.last);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // Start transfer and let the 600ms polling timer finish
        await tester.tap(find.text('Перенести'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 700));
        await tester.pump();

        expect(fakeCore.lastStartedLike, isTrue);
        expect(
          fakeCore.lastStartedList?.items.map((e) => e.title).toList(),
          ['Newest', 'Middle', 'Oldest'],
        );

        // Favorites MUST be in exact [Newest, Middle, Oldest, Pre-Existing] order!
        final favs = await fakeCore.crateApiLibraryFavorites();
        expect(
          favs.map((t) => t.id).toList(),
          ['y_newest', 'y_middle', 'y_oldest', 'pre_existing'],
        );

        // Created playlist MUST also preserve [Newest, Middle, Oldest]!
        final playlists = await fakeCore.crateApiLibraryPlaylists();
        final importedPl =
            playlists.firstWhere((PlaylistInfo p) => p.name == 'Мне нравится');
        expect(
          importedPl.tracks.map((t) => t.id).toList(),
          ['y_newest', 'y_middle', 'y_oldest'],
        );

        // Both library version notifiers must have bumped on completion.
        expect(playlistsVersion.value, greaterThan(plVerBefore));
        expect(favoritesVersion.value, greaterThan(favVerBefore));
      },
    );

    testWidgets(
      'ImportPage importing into Playlist only (like=false) keeps [Track1, Track2, Track3]',
      (tester) async {
        fakeCore.nextFetchList = ImportList(
          service: 'yandex',
          name: 'Дорожный микс',
          items: [
            ImportItem(
              title: 'Track 1',
              artist: 'A',
              durationSec: 180,
              track: _track('tr_1', 'Track 1', artist: 'A'),
            ),
            ImportItem(
              title: 'Track 2',
              artist: 'B',
              durationSec: 190,
              track: _track('tr_2', 'Track 2', artist: 'B'),
            ),
            ImportItem(
              title: 'Track 3',
              artist: 'C',
              durationSec: 200,
              track: _track('tr_3', 'Track 3', artist: 'C'),
            ),
          ],
        );

        await tester.pumpWidget(
          const MaterialApp(home: ImportPage()),
        );
        await tester.pump();

        await tester.enterText(
          find.byType(TextField).first,
          'https://music.yandex.ru/users/demo/playlists/1001',
        );
        await tester.pump();
        await tester.tap(find.text('Найти'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // Keep "Ещё и в Любимое" OFF and tap "Перенести"
        await tester.tap(find.text('Перенести'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 700));
        await tester.pump();

        expect(fakeCore.lastStartedLike, isFalse);
        expect(await fakeCore.crateApiLibraryFavorites(), isEmpty);

        final playlists = await fakeCore.crateApiLibraryPlaylists();
        final importedPl =
            playlists.firstWhere((p) => p.name == 'Дорожный микс');
        expect(
          importedPl.tracks.map((t) => t.id).toList(),
          ['tr_1', 'tr_2', 'tr_3'],
        );
      },
    );
  });
}
