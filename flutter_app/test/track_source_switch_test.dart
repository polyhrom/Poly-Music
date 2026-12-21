import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/artist_page.dart' show showTrackMenu;
import 'package:poly_music/audio.dart'
    show
        PolyAudioHandler,
        TrackSourceReplaceResult,
        replaceMatchingTracksInList;
import 'package:poly_music/i18n.dart' show appLang;
import 'package:poly_music/main.dart' as app_main;
import 'package:poly_music/src/rust/api/core.dart' show Track;
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/track_source_switch.dart';
import 'package:poly_music/web_core.dart';

class _FakeSourceSwitchCore extends WebRustCore {
  Map<String, List<Track>> resultsBySource = {};
  Set<String> failingSources = {};
  final List<(String query, String source)> searchCalls = [];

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
  Future<bool> crateApiLibraryIsFavorite({
    required String source,
    required String id,
  }) async =>
      false;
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

  @override
  Track? get current =>
      tracks.isEmpty ? null : tracks[currentIndex.clamp(0, tracks.length - 1)];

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
  double durationSec = 240,
}) =>
    Track(
      source: source,
      id: id,
      title: title,
      artist: artist,
      artwork: null,
      durationSec: durationSec,
      url: 'https://example.com/$source/$id',
    );

void main() {
  late _FakeSourceSwitchCore fakeCore;
  late _FakeWaveAudioHandler fakeAudio;

  setUpAll(() {
    fakeCore = _FakeSourceSwitchCore();
    RustLib.initMock(api: fakeCore);
    fakeAudio = _FakeWaveAudioHandler();
    app_main.audio = fakeAudio;
  });

  setUp(() {
    appLang.value = 'ru';
    fakeCore.resultsBySource = {};
    fakeCore.failingSources = {};
    fakeCore.searchCalls.clear();
    fakeAudio.isWave = true;
    fakeAudio.currentIndex = 0;
    fakeAudio.replaceCalls.clear();
    fakeAudio.tracks = [
      _track('youtube', 'yt-censored', 'Harder Better Faster Stronger'),
      _track('soundcloud', 'sc-next', 'Instant Crush'),
    ];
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

    test('alternativeProvidersForSource puts other providers before current', () {
      expect(
        alternativeProvidersForSource('youtube'),
        ['soundcloud', 'spotify', 'bandcamp', 'youtube'],
      );
      expect(
        alternativeProvidersForSource('soundcloud'),
        ['youtube', 'spotify', 'bandcamp', 'soundcloud'],
      );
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
        orig, // exact duplicate of original -> excluded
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
  });

  group('Track source switch UI & My Wave preservation', () {
    testWidgets('mobile ⋮ menu opens bottom sheet, swaps track in-place without resetting My Wave', (tester) async {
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

    testWidgets('English localization renders Switch source & Source switched snackbar', (tester) async {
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
      expect(find.text('All · 1'), findsOneWidget);

      await tester.tap(find.text('HBFS Alt'));
      await tester.pumpAndSettle();

      expect(find.text('Source switched: SoundCloud'), findsOneWidget);
      expect(fakeAudio.isWave, isTrue);
      expect(tester.takeException(), isNull);
    });
  });
}
