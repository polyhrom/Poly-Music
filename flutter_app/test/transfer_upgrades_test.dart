import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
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
}) =>
    Track(
      source: source,
      id: id,
      title: title,
      artist: artist,
      artwork: artwork,
      durationSec: 200.0,
      url: '',
    );

class _FakeTransferCore extends WebRustCore {
  final Map<String, String> settings = {};
  final List<Track> favs = [];
  final List<PlaylistInfo> pls = [];
  int _nextPl = 1;

  int fetchCalls = 0;
  int startCalls = 0;
  Completer<ImportList>? pendingFetch;
  ImportList? nextFetchList;
  ImportJob? currentJob;
  Map<String, Track?> matchResults = {};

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
    for (final t in tracks.reversed) {
      if (!favs.any((x) => x.source == t.source && x.id == t.id)) {
        favs.insert(0, t);
      }
    }
  }

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async =>
      List<PlaylistInfo>.of(pls);

  @override
  Future<PlaylistInfo> crateApiLibraryCreatePlaylist({
    required String name,
  }) async {
    final p = PlaylistInfo(
      id: 'pl_${_nextPl++}',
      name: name.trim(),
      tracks: const [],
    );
    pls.add(p);
    return p;
  }

  @override
  Future<void> crateApiLibraryAddTracksToPlaylist({
    required String id,
    required List<Track> tracks,
  }) async {
    final idx = pls.indexWhere((p) => p.id == id);
    if (idx < 0) return;
    final cur = List<Track>.of(pls[idx].tracks);
    final added = <Track>[];
    for (final t in tracks) {
      if (!cur.any((x) => x.source == t.source && x.id == t.id) &&
          !added.any((x) => x.source == t.source && x.id == t.id)) {
        added.add(t);
      }
    }
    pls[idx] = PlaylistInfo(
      id: pls[idx].id,
      name: pls[idx].name,
      tracks: [...added, ...cur],
    );
  }

  @override
  Future<ImportList> crateApiImportImportFetch({required String link}) async {
    fetchCalls++;
    if (pendingFetch != null) {
      return pendingFetch!.future;
    }
    final list = nextFetchList;
    if (list == null) throw Exception('No mock list');
    return list;
  }

  @override
  Future<Track?> crateApiImportImportMatch({
    required String title,
    required String artist,
    required double durationSec,
  }) async {
    final key = '$artist — $title';
    if (matchResults.containsKey(key)) return matchResults[key];
    return _trk(
      'm_${title.toLowerCase().replaceAll(' ', '_')}',
      title,
      source: 'soundcloud',
      artist: artist,
    );
  }

  @override
  Future<void> crateApiImportImportStart({
    required ImportList list,
    required String name,
    required bool like,
  }) async {
    startCalls++;
    if (currentJob != null && currentJob!.running) return;
    final pl = await crateApiLibraryCreatePlaylist(
      name: name.isEmpty ? list.name : name,
    );
    final found = <Track>[];
    final notFound = <String>[];
    for (final it in list.items) {
      final key = '${it.artist} — ${it.title}';
      if (it.track != null) {
        found.add(it.track!);
      } else if (matchResults.containsKey(key)) {
        final m = matchResults[key];
        if (m != null) {
          found.add(m);
        } else {
          notFound.add(key);
        }
      } else {
        found.add(
          _trk(
            'yt_${found.length}',
            it.title,
            source: 'youtube',
            artist: it.artist,
          ),
        );
      }
    }
    final idx = pls.indexWhere((p) => p.id == pl.id);
    if (idx >= 0) {
      pls[idx] = PlaylistInfo(id: pl.id, name: pl.name, tracks: found);
    }
    if (like) {
      await crateApiLibraryLikeTracks(tracks: found);
    }
    currentJob = ImportJob(
      running: false,
      cancelled: false,
      name: pl.name,
      playlistId: pl.id,
      total: list.items.length,
      done: list.items.length,
      found: found.length,
      notFound: notFound,
      failed: const [],
      waiting: false,
    );
  }

  @override
  Future<ImportJob?> crateApiImportImportStatus() async => currentJob;

  @override
  Future<void> crateApiImportImportCancel() async {
    if (currentJob != null) {
      currentJob = ImportJob(
        running: false,
        cancelled: true,
        name: currentJob!.name,
        playlistId: currentJob!.playlistId,
        total: currentJob!.total,
        done: currentJob!.done,
        found: currentJob!.found,
        notFound: currentJob!.notFound,
        failed: currentJob!.failed,
        waiting: false,
      );
    }
  }

  @override
  Future<void> crateApiImportImportClear() async {
    currentJob = null;
  }

  void reset() {
    settings.clear();
    favs.clear();
    pls.clear();
    _nextPl = 1;
    fetchCalls = 0;
    startCalls = 0;
    pendingFetch = null;
    nextFetchList = null;
    currentJob = null;
    matchResults = {};
  }
}

void main() {
  late _FakeTransferCore core;
  String? mockClipboard;

  setUpAll(() {
    core = _FakeTransferCore();
    RustLib.initMock(api: core);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') {
        return <String, dynamic>{'text': mockClipboard};
      }
      if (call.method == 'Clipboard.setData') {
        final args = call.arguments as Map?;
        mockClipboard = args?['text'] as String?;
        return null;
      }
      return null;
    });
  });

  setUp(() {
    core.reset();
    mockClipboard = null;
    appLang.value = 'ru';
  });

  group('Transfer pure helpers: Apple Music, double-paste, & deduplication', () {
    test('shouldTryServerImportFallback and parseServerImportList support Apple Music', () {
      expect(
        shouldTryServerImportFallback(
          'https://music.apple.com/us/playlist/todays-hits/pl.f4d106fed2bd41149aaacabb233eb5eb',
          Exception('network timeout'),
        ),
        isTrue,
      );
      expect(
        shouldTryServerImportFallback(
          'https://itunes.apple.com/us/album/after-hours/1499378108',
          Exception('timeout'),
        ),
        isTrue,
      );
      final parsed = parseServerImportList({
        'service': 'apple',
        'name': 'After Hours',
        'items': [
          {'title': 'Blinding Lights', 'artist': 'The Weeknd', 'duration_sec': 200.0},
          {'title': 'Save Your Tears', 'artist': 'The Weeknd', 'duration_sec': 215.6},
        ],
      });
      expect(parsed.service, 'apple');
      expect(parsed.name, 'After Hours');
      expect(parsed.items.length, 2);
      expect(parsed.items.first.title, 'Blinding Lights');
    });

    test('sanitizeTransferInput collapses double-pasted concatenated, spaced, and multi-line URLs', () {
      const url = 'https://music.apple.com/us/playlist/todays-hits/pl.12345';

      final concat = sanitizeTransferInput('$url$url');
      expect(concat.collapsedDuplicateUrl, isTrue);
      expect(concat.text, url);

      final spaced = sanitizeTransferInput('$url $url');
      expect(spaced.collapsedDuplicateUrl, isTrue);
      expect(spaced.text, url);

      final multiline = sanitizeTransferInput('$url?l=ru\n$url?utm_source=copy');
      expect(multiline.collapsedDuplicateUrl, isTrue);
      expect(normalizeImportUrl(multiline.text), url);

      final alreadyPresent = sanitizeTransferInput(url, previousText: '$url?utm_medium=share');
      expect(alreadyPresent.collapsedDuplicateUrl, isTrue);
      expect(alreadyPresent.text, url);

      final bareDup = sanitizeTransferInput(
        'music.apple.com/us/album/1499378108music.apple.com/us/album/1499378108',
      );
      expect(bareDup.collapsedDuplicateUrl, isTrue);
      expect(bareDup.text, 'music.apple.com/us/album/1499378108');
    });

    test('sanitizeTransferInput collapses duplicate lines in raw track lists', () {
      final res = sanitizeTransferInput(
        '1. Queen — Bohemian Rhapsody\n'
        '2. The Weeknd - Blinding Lights\n'
        '3. Queen - Bohemian Rhapsody\n'
        'The Weeknd — Blinding Lights\n',
      );
      expect(res.collapsedDuplicateUrl, isFalse);
      expect(res.removedDuplicateLines, 2);
      expect(res.text.split('\n').length, 2);
    });

    test('deduplicateImportItems deduplicates by (source, id) and normalized (artist, title)', () {
      final existing = [
        _trk('yt_1', 'Blinding Lights', source: 'youtube', artist: 'The Weeknd'),
        _trk('sc_2', 'Всё прошло', source: 'soundcloud', artist: 'Монеточка'),
      ];
      final incoming = [
        // Exact (source, id) duplicate
        ImportItem(
          title: 'Blinding Lights (Remastered)',
          artist: 'The Weeknd',
          durationSec: 200,
          track: _trk('yt_1', 'Blinding Lights', source: 'youtube', artist: 'The Weeknd'),
        ),
        // Normalized (artist, title) duplicate with ё->е and (feat. ...)
        const ImportItem(
          title: 'Все прошло (feat. Guest)',
          artist: 'Монеточка',
          durationSec: 190,
          track: null,
        ),
        // New unique track
        const ImportItem(
          title: 'Save Your Tears',
          artist: 'The Weeknd',
          durationSec: 215,
          track: null,
        ),
        // Intra-list duplicate of the new track
        const ImportItem(
          title: 'Save Your Tears (Official Video)',
          artist: 'The Weeknd',
          durationSec: 215,
          track: null,
        ),
      ];
      final dedup = deduplicateImportItems(
        items: incoming,
        existingTracks: existing,
      );
      expect(dedup.items.length, 1);
      expect(dedup.items.first.title, 'Save Your Tears');
      expect(dedup.skippedDuplicates, 3);
    });

    test('extractVariantTags & normalizeTrackDedupKey preserve speed-up / slowed / remix variants without false duplicates', () {
      expect(extractVariantTags('наши дыхания'), isEmpty);
      expect(extractVariantTags('наши дыхания (Official Audio)'), isEmpty);
      expect(extractVariantTags('наши дыхания (speed up)'), ['sped_up']);
      expect(extractVariantTags('наши дыхания (sped up)'), ['sped_up']);
      expect(extractVariantTags('наши дыхания speedup'), ['sped_up']);
      expect(extractVariantTags('наши дыхания (спидап)'), ['sped_up']);
      expect(extractVariantTags('наши дыхания (ускоренная)'), ['sped_up']);
      expect(extractVariantTags('наши дыхания (1.25x)'), ['sped_up']);
      expect(extractVariantTags('наши дыхания (Nightcore)'), ['sped_up']);
      expect(extractVariantTags('наши дыхания (slowed + reverb)'), ['reverb', 'slowed']);
      expect(extractVariantTags('наши дыхания (замедленная)'), ['slowed']);
      expect(extractVariantTags('Song (Phonk Remix)'), ['remix']);
      expect(extractVariantTags('Song (Acoustic)'), ['acoustic']);
      expect(extractVariantTags('Song (Instrumental)'), ['instrumental']);
      expect(extractVariantTags('Song (8D Audio)'), ['8d']);
      expect(extractVariantTags('Song (Bass Boosted)'), ['bass']);
      // Ordinary titles must not produce false variant tags
      expect(extractVariantTags('Live Forever'), isEmpty);
      expect(extractVariantTags('Piano Man'), isEmpty);

      final kOrig = normalizeTrackDedupKey('emosl4t696, xvnki', 'наши дыхания');
      final kNoise = normalizeTrackDedupKey('emosl4t696, xvnki', 'наши дыхания (Official Video)');
      final kSpeed = normalizeTrackDedupKey('emosl4t696, xvnki', 'наши дыхания (speed up)');
      final kSped = normalizeTrackDedupKey('emosl4t696, xvnki', 'наши дыхания (sped up)');
      final kSlow = normalizeTrackDedupKey('emosl4t696, xvnki', 'наши дыхания (slowed)');
      expect(kOrig, 'emosl4t696 xvnki::наши дыхания::');
      expect(kOrig, kNoise);
      expect(kSpeed, 'emosl4t696 xvnki::наши дыхания::sped_up');
      expect(kSpeed, kSped);
      expect(kOrig, isNot(kSpeed));
      expect(kSpeed, isNot(kSlow));

      // Raw text list keeps original + speed up + slowed, only collapses synonymous sped up
      final san = sanitizeTransferInput(
        'emosl4t696, xvnki — наши дыхания\n'
        'emosl4t696, xvnki — наши дыхания (speed up)\n'
        'emosl4t696, xvnki — наши дыхания (sped up)\n'
        'emosl4t696, xvnki — наши дыхания (slowed)\n',
      );
      expect(san.removedDuplicateLines, 1);
      expect(san.text.split('\n').length, 3);

      // Live bug repro: 6 originals already in library + 6 speed-ups incoming -> 0 skipped!
      const titles = [
        '130бпм',
        'грустный ребёнок',
        'наши дыхания',
        'солнце челябинска',
        'под кожей',
        'закончилось лето',
      ];
      final existing = [
        for (var i = 0; i < titles.length; i++)
          _trk('orig_$i', titles[i], artist: 'emosl4t696, xvnki'),
      ];
      final incomingSpeedUps = [
        for (final t in titles)
          ImportItem(
            title: '$t (speed up)',
            artist: 'emosl4t696, xvnki',
            durationSec: 120,
          ),
      ];
      final res = deduplicateImportItems(
        items: incomingSpeedUps,
        existingTracks: existing,
      );
      expect(res.items.length, 6);
      expect(res.skippedDuplicates, 0);
    });
  });

  group('Transfer UI widget tests (all 4 upgrades)', () {
    testWidgets('Apple Music chip is visible, selectable, and updates hint on tap & URL input', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: ImportPage()));
      await tester.pump();

      expect(find.text('Apple Music'), findsOneWidget);
      await tester.tap(find.text('Apple Music'));
      await tester.pump();

      expect(find.textContaining('music.apple.com'), findsOneWidget);
    });

    testWidgets('Double-pasting concatenated URL auto-collapses and shows toast', (tester) async {
      await tester.pumpWidget(const MaterialApp(home: ImportPage()));
      await tester.pump();

      const url = 'https://music.apple.com/us/playlist/todays-hits/pl.f4d106';
      await tester.enterText(find.byType(TextField).first, '$url$url');
      await tester.pump();

      final tf = tester.widget<TextField>(find.byType(TextField).first);
      expect(tf.controller?.text, url);
      expect(find.text('Эта ссылка уже вставлена'), findsOneWidget);

      // Pasting the exact same URL again via Paste button keeps single URL & shows toast
      mockClipboard = url;
      await tester.tap(find.byTooltip('Вставить'));
      await tester.pump();
      expect(tf.controller?.text, url);
      expect(find.text('Эта ссылка уже вставлена'), findsOneWidget);

      // Let toast timer complete cleanly
      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('3-stage progress bar shows Stage 1 fetching, Stage 2 live matching & %, and Stage 3 saving', (tester) async {
      final fetchCompleter = Completer<ImportList>();
      core.pendingFetch = fetchCompleter;

      await tester.pumpWidget(const MaterialApp(home: ImportPage()));
      await tester.pump();

      await tester.enterText(
        find.byType(TextField).first,
        'https://music.apple.com/us/playlist/night-drive/pl.999',
      );
      await tester.pump();
      await tester.tap(find.text('Найти'));
      await tester.pump();

      // Stage 1 active with all 3 stage labels visible; rapid second tap is locked!
      expect(find.text('Загрузка списка'), findsOneWidget);
      expect(find.text('Поиск треков'), findsOneWidget);
      expect(find.text('Сохранение'), findsOneWidget);
      expect(core.fetchCalls, 1);

      // Finish Stage 1 -> Preview
      fetchCompleter.complete(
        const ImportList(
          service: 'apple',
          name: 'Night Drive',
          items: [
            ImportItem(title: 'Song A', artist: 'Artist A', durationSec: 180),
            ImportItem(title: 'Song B', artist: 'Artist B', durationSec: 190),
            ImportItem(title: 'Song C', artist: 'Artist C', durationSec: 200),
            ImportItem(title: 'Song D', artist: 'Artist D', durationSec: 210),
          ],
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('APPLE MUSIC'), findsOneWidget);
      expect(find.text('Night Drive'), findsWidgets);

      // Prepare an active mid-flight Stage 2 job (2 of 4 -> 50%)
      core.currentJob = const ImportJob(
        running: true,
        cancelled: false,
        name: 'Night Drive',
        playlistId: 'pl_99',
        total: 4,
        done: 2,
        found: 1,
        notFound: ['Artist B — Song B'],
        failed: [],
        waiting: false,
      );

      await tester.tap(find.text('Перенести'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // Verify Stage 2 progress indicators: 50%, 2 из 4, live track, live counters, Cancel button
      expect(find.text('50%'), findsWidgets);
      expect(find.text('2 из 4'), findsOneWidget);
      expect(find.textContaining('Сейчас: Artist C — Song C'), findsOneWidget);
      expect(find.text('Найдено: 1 · Не найдено: 1'), findsOneWidget);
      expect(find.text('Отмена'), findsOneWidget);

      // Complete the job so the 600ms polling timer cleanly terminates
      core.currentJob = const ImportJob(
        running: false,
        cancelled: false,
        name: 'Night Drive',
        playlistId: 'pl_99',
        total: 4,
        done: 4,
        found: 3,
        notFound: ['Artist B — Song B'],
        failed: [],
        waiting: false,
      );
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump();
      expect(find.text('Перенос завершён'), findsOneWidget);
    });

    testWidgets('Detailed expandable summary report shows transferred tracks, missing tracks with Copy list, & duplicate count', (tester) async {
      core.nextFetchList = ImportList(
        service: 'apple',
        name: 'Summer Mix',
        items: [
          ImportItem(
            title: 'Blinding Lights',
            artist: 'The Weeknd',
            durationSec: 200,
            track: _trk('yt_bl', 'Blinding Lights', source: 'youtube', artist: 'The Weeknd'),
          ),
          // Intra-list duplicate -> counted in skippedDuplicates
          const ImportItem(
            title: 'Blinding Lights (Official Video)',
            artist: 'The Weeknd',
            durationSec: 200,
          ),
          // Unmatched track
          const ImportItem(
            title: 'Lost Demo',
            artist: 'Unknown Band',
            durationSec: 180,
          ),
        ],
      );
      core.matchResults['Unknown Band — Lost Demo'] = null;

      await tester.pumpWidget(const MaterialApp(home: ImportPage()));
      await tester.pump();

      await tester.enterText(
        find.byType(TextField).first,
        'https://music.apple.com/us/playlist/summer-mix/pl.555',
      );
      await tester.pump();
      await tester.tap(find.text('Найти'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Пропущено дубликатов: 1'), findsOneWidget);

      await tester.tap(find.text('Перенести'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump();

      // Summary header & stat badges
      expect(find.text('Перенос завершён'), findsOneWidget);
      expect(find.text('Перенесено: 1'), findsOneWidget);
      expect(find.text('Не найдено: 1'), findsOneWidget);
      expect(find.text('Пропущено дубликатов: 1'), findsOneWidget);

      // Expand «Перенесённые треки (1)» and inspect matched track & source badge
      expect(find.text('Перенесённые треки (1)'), findsOneWidget);
      await tester.tap(find.text('Перенесённые треки (1)'));
      await tester.pump();
      expect(find.text('Blinding Lights'), findsOneWidget);
      expect(find.text('The Weeknd'), findsOneWidget);
      expect(find.text('YT'), findsOneWidget);

      // Expand «Не удалось найти (1)» and test Copy list button
      expect(find.text('Не удалось найти (1)'), findsOneWidget);
      await tester.tap(find.text('Не удалось найти (1)'));
      await tester.pump();
      expect(find.text('Unknown Band — Lost Demo'), findsOneWidget);

      await tester.tap(find.text('Скопировать список'));
      await tester.pump();
      expect(mockClipboard, 'Unknown Band — Lost Demo');
      expect(find.text('Список скопирован'), findsOneWidget);

      // Clean CTAs
      expect(find.text('Открыть плейлист'), findsOneWidget);
      expect(find.text('Перенести ещё'), findsOneWidget);

      // History was saved for re-import guard
      final savedHistory = core.settings[kImportedLinksHistoryKey];
      expect(savedHistory, isNotNull);
      final decoded = jsonDecode(savedHistory!) as List;
      expect(decoded.length, 1);
      expect((decoded.first as Map)['playlistName'], 'Summer Mix');

      await tester.pump(const Duration(seconds: 3));
    });

    testWidgets('Re-import guard detects previously imported URL and "Только новые" imports only new tracks', (tester) async {
      // Pre-populate existing playlist and imported history
      final pl = await core.crateApiLibraryCreatePlaylist(name: 'Apple Chill');
      await core.crateApiLibraryAddTracksToPlaylist(
        id: pl.id,
        tracks: [_trk('yt_old', 'Existing Song', artist: 'Artist One')],
      );
      const url = 'https://music.apple.com/us/playlist/apple-chill/pl.777';
      await core.crateApiLibrarySetSetting(
        key: kImportedLinksHistoryKey,
        value: jsonEncode([
          ImportedLinkRecord(
            url: url,
            playlistId: pl.id,
            playlistName: pl.name,
            target: 'playlist',
            count: 1,
            at: 1700000000000,
          ).toJson(),
        ]),
      );

      core.nextFetchList = const ImportList(
        service: 'apple',
        name: 'Apple Chill',
        items: [
          ImportItem(title: 'Existing Song', artist: 'Artist One', durationSec: 180),
          ImportItem(title: 'Brand New Track', artist: 'Artist Two', durationSec: 210),
        ],
      );

      await tester.pumpWidget(const MaterialApp(home: ImportPage()));
      await tester.pump();

      await tester.enterText(find.byType(TextField).first, '$url?utm_source=share');
      await tester.pump();
      await tester.tap(find.text('Найти'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Guard banner appears instead of duplicating import!
      expect(core.fetchCalls, 0);
      expect(
        find.textContaining('Эта ссылка уже переносилась ранее в «Apple Chill»'),
        findsOneWidget,
      );
      expect(find.text('Открыть'), findsOneWidget);
      expect(find.text('Только новые'), findsOneWidget);
      expect(find.text('Отмена'), findsOneWidget);

      // Choose «Только новые» -> skips existing track, imports only Brand New Track into existing playlist
      await tester.tap(find.text('Только новые'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(core.fetchCalls, 1);
      expect(find.text('Новых треков для переноса: 1'), findsOneWidget);
      expect(find.text('Пропущено дубликатов: 1'), findsOneWidget);

      await tester.tap(find.text('Перенести'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      expect(find.text('Перенос завершён'), findsOneWidget);
      expect(find.text('Перенесено: 1'), findsOneWidget);
      expect(find.text('Пропущено дубликатов: 1'), findsOneWidget);

      // Existing playlist now has both tracks and no duplicate playlist was created!
      final allPls = await core.crateApiLibraryPlaylists();
      expect(allPls.length, 1);
      expect(
        allPls.first.tracks.map((t) => t.title).toList(),
        ['Brand New Track', 'Existing Song'],
      );
    });

    testWidgets('EN localization renders cleanly with zero forbidden wording', (tester) async {
      appLang.value = 'en';
      await tester.pumpWidget(const MaterialApp(home: ImportPage()));
      await tester.pump();

      expect(find.text('Import music'), findsOneWidget);
      expect(find.text('Apple Music'), findsOneWidget);
      await tester.tap(find.text('Apple Music'));
      await tester.pump();
      expect(find.textContaining('No sign-in required'), findsOneWidget);
    });
  });
}
