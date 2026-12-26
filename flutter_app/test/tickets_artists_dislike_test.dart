import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/api.dart';
import 'package:poly_music/dont_recommend_sheet.dart';
import 'package:poly_music/i18n.dart';
import 'package:poly_music/smart_wave.dart';
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/src/rust/api/library.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/sync.dart';
import 'package:poly_music/wave_feedback.dart';
import 'package:poly_music/wave_taste_picker.dart';
import 'package:poly_music/web_core.dart';

class _TicketFakeCore extends WebRustCore {
  final Map<String, String> settings = {};
  final List<FollowedArtist> followedList = [];
  final List<String> nopeLines = [];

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
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async =>
      List<FollowedArtist>.of(followedList);

  @override
  Future<bool> crateApiLibraryFollowArtist({
    required String source,
    required String name,
    String? avatar,
  }) async {
    if (!followedList.any((a) => a.source == source && a.name == name)) {
      followedList.add(
        FollowedArtist(source: source, name: name, avatar: avatar),
      );
    }
    return true;
  }

  @override
  Future<bool> crateApiLibraryUnfollowArtist({
    required String source,
    required String name,
  }) async {
    followedList.removeWhere((a) => a.source == source && a.name == name);
    return false;
  }

  @override
  Future<void> crateApiLibraryNotInterested({
    required String source,
    required String id,
  }) async {
    final entry = '$source:$id';
    nopeLines.remove(entry);
    nopeLines.insert(0, entry);
  }

  @override
  Future<String> crateApiLibrarySyncExport({required String key}) async {
    if (key == 'nope') return nopeLines.join('\n');
    if (key == 'followed') {
      return followedList
          .map((a) => '${a.source}\u001f${a.name}\u001f${a.avatar ?? ''}')
          .join('\n');
    }
    return '';
  }

  @override
  Future<void> crateApiLibrarySyncImport({
    required String key,
    required String value,
  }) async {
    if (key == 'nope') {
      nopeLines
        ..clear()
        ..addAll(
          value.split('\n').map((e) => e.trim()).where((e) => e.isNotEmpty),
        );
    }
  }
}

void main() {
  late _TicketFakeCore core;

  setUpAll(() {
    core = _TicketFakeCore();
    RustLib.initMock(api: core);
  });

  setUp(() {
    core.settings.clear();
    core.followedList.clear();
    core.nopeLines.clear();
    appLang.value = 'ru';
    resetSyncTestingOverrides();
    debugWaveBanTrackOverride = null;
    debugWaveBanArtistOverride = null;
    debugFetchWaveArtistSuggestionsOverride = null;
    WaveFeedback.clear();
    waveBans.value = const [];
    waveTrackBans.value = const [];
  });

  tearDown(() {
    appLang.value = 'ru';
    resetSyncTestingOverrides();
    debugWaveBanTrackOverride = null;
    debugWaveBanArtistOverride = null;
    debugFetchWaveArtistSuggestionsOverride = null;
  });

  group('Ticket A — WaveTastePickerPage count parity, expand/collapse & error rollback', () {
    List<WaveArtistSuggestion> makeDataset({
      required int followedCount,
      required int suggestedCount,
    }) {
      return [
        for (var i = 1; i <= followedCount; i++)
          WaveArtistSuggestion(
            name: 'Followed $i',
            ak: 'followed_$i',
            source: 'soundcloud',
            followed: true,
            reason: 'Выбрано',
          ),
        for (var i = 1; i <= suggestedCount; i++)
          WaveArtistSuggestion(
            name: 'Suggested $i',
            ak: 'suggested_$i',
            source: 'youtube',
            followed: false,
            reason: 'Похожий артист',
          ),
      ];
    }

    testWidgets(
      'keeps header, ВЫБРАНО · N, and Готово · N in 100% sync for 26 followed artists with clean expand/collapse',
      (tester) async {
        tester.view.physicalSize = const Size(900, 1400);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final data = makeDataset(followedCount: 26, suggestedCount: 3);
        debugFetchWaveArtistSuggestionsOverride = ({
          String query = '',
          int limit = 28,
        }) async =>
            (artists: data, followedCount: 26);

        await tester.pumpWidget(
          const MaterialApp(home: WaveTastePickerPage()),
        );
        await tester.pumpAndSettle();

        expect(
          find.text('Выбрано: 26 · волна подстраивается под них'),
          findsOneWidget,
        );
        expect(find.text('ВЫБРАНО · 26'), findsOneWidget);
        expect(find.text('Готово · 26'), findsOneWidget);

        // Collapsed at 24 items initially, showing "Показать всех (26)" button
        expect(find.text('Показать всех (26)'), findsOneWidget);
        expect(find.text('Followed 26'), findsNothing);

        // Expand shows all 26 and switches toggle to "Свернуть"
        await tester.ensureVisible(find.text('Показать всех (26)'));
        await tester.tap(find.text('Показать всех (26)'));
        await tester.pumpAndSettle();

        expect(find.text('Свернуть'), findsOneWidget);
        expect(find.text('Followed 26'), findsOneWidget);
        expect(find.text('ВЫБРАНО · 26'), findsOneWidget);

        // Collapse again keeps ВЫБРАНО · 26 intact
        await tester.ensureVisible(find.text('Свернуть'));
        await tester.tap(find.text('Свернуть'));
        await tester.pumpAndSettle();
        expect(find.text('Показать всех (26)'), findsOneWidget);
        expect(find.text('ВЫБРАНО · 26'), findsOneWidget);
      },
    );

    testWidgets(
      'awaits server on follow, rolls back optimistic tile & count + shows SnackBar on server failure',
      (tester) async {
        tester.view.physicalSize = const Size(900, 1200);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        var failServer = true;
        final serverFollows = <String>{'followed_1', 'followed_2'};
        debugFetchWaveArtistSuggestionsOverride = ({
          String query = '',
          int limit = 28,
        }) async {
          final items = [
            WaveArtistSuggestion(
              name: 'Followed 1',
              ak: 'followed_1',
              source: 'soundcloud',
              followed: serverFollows.contains('followed_1'),
              reason: 'Выбрано',
            ),
            WaveArtistSuggestion(
              name: 'Followed 2',
              ak: 'followed_2',
              source: 'soundcloud',
              followed: serverFollows.contains('followed_2'),
              reason: 'Выбрано',
            ),
            WaveArtistSuggestion(
              name: 'Suggested 1',
              ak: 'suggested_1',
              source: 'youtube',
              followed: serverFollows.contains('suggested_1'),
              reason: 'Похожий',
            ),
          ];
          return (artists: items, followedCount: serverFollows.length);
        };

        final pendingCompleter = Completer<Map<String, dynamic>>();
        debugFollowArtistOverride = (src, name, {avatar}) async {
          if (failServer) {
            return pendingCompleter.future;
          }
          serverFollows.add('suggested_1');
          return {'ok': true};
        };

        await tester.pumpWidget(
          const MaterialApp(home: WaveTastePickerPage()),
        );
        await tester.pumpAndSettle();

        expect(find.text('ВЫБРАНО · 2'), findsOneWidget);
        expect(find.text('Готово · 2'), findsOneWidget);

        // Tap Suggested 1 while server call is pending -> optimistic count = 3
        await tester.tap(find.text('Suggested 1'));
        await tester.pump();
        expect(find.text('ВЫБРАНО · 3'), findsOneWidget);
        expect(find.text('Готово · 3'), findsOneWidget);

        // Reject server call -> rolls back to 2 and shows error SnackBar
        pendingCompleter.completeError(ApiException('too_many_requests', null, 429));
        await tester.pumpAndSettle();

        expect(find.text('ВЫБРАНО · 2'), findsOneWidget);
        expect(find.text('Готово · 2'), findsOneWidget);
        expect(
          find.text('Не удалось обновить подписку — попробуй ещё раз'),
          findsOneWidget,
        );
        expect(core.followedList, isEmpty);

        // Now succeed -> count stays at 3 even after 650ms silent refresh!
        failServer = false;
        await tester.tap(find.text('Suggested 1'));
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds: 800));
        await tester.pumpAndSettle();

        expect(find.text('ВЫБРАНО · 3'), findsOneWidget);
        expect(find.text('Готово · 3'), findsOneWidget);
        expect(
          find.text('Выбрано: 3 · волна подстраивается под них'),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'triggers silent similar-artist refresh 650ms after follow once _busyAks drains (and defers while busy)',
      (tester) async {
        tester.view.physicalSize = const Size(900, 1200);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        var fetchCount = 0;
        final serverFollows = <String>{'followed_1'};
        debugFetchWaveArtistSuggestionsOverride = ({
          String query = '',
          int limit = 28,
        }) async {
          fetchCount++;
          final items = <WaveArtistSuggestion>[
            WaveArtistSuggestion(
              name: 'Followed 1',
              ak: 'followed_1',
              source: 'soundcloud',
              followed: serverFollows.contains('followed_1'),
              reason: 'Выбрано',
            ),
            WaveArtistSuggestion(
              name: 'Suggested A',
              ak: 'suggested_a',
              source: 'youtube',
              followed: serverFollows.contains('suggested_a'),
              reason: 'Похожий',
            ),
            WaveArtistSuggestion(
              name: 'Suggested B',
              ak: 'suggested_b',
              source: 'youtube',
              followed: serverFollows.contains('suggested_b'),
              reason: 'Похожий',
            ),
            if (serverFollows.contains('suggested_a'))
              const WaveArtistSuggestion(
                name: 'Dynamic Similar C',
                ak: 'dynamic_c',
                source: 'soundcloud',
                followed: false,
                reason: 'Похож на Suggested A',
              ),
          ];
          return (artists: items, followedCount: serverFollows.length);
        };

        final secondFollowCompleter = Completer<Map<String, dynamic>>();
        debugFollowArtistOverride = (src, name, {avatar}) async {
          if (name == 'Suggested B') {
            await secondFollowCompleter.future;
            serverFollows.add('suggested_b');
            return {'ok': true};
          }
          serverFollows.add('suggested_a');
          return {'ok': true};
        };

        await tester.pumpWidget(
          const MaterialApp(home: WaveTastePickerPage()),
        );
        await tester.pumpAndSettle();
        expect(fetchCount, 1);
        expect(find.text('Dynamic Similar C'), findsNothing);

        // Tap Suggested A (completes immediately) and immediately tap Suggested B (stays in flight)
        await tester.tap(find.text('Suggested A'));
        await tester.pump();
        await tester.tap(find.text('Suggested B'));
        await tester.pump();

        // Advance > 650ms while Suggested B is STILL in flight: silent refresh MUST stay deferred!
        await tester.pump(const Duration(milliseconds: 750));
        expect(fetchCount, 1);

        // Complete Suggested B -> _busyAks drains -> silent refresh schedules and fires after 650ms!
        secondFollowCompleter.complete({'ok': true});
        await tester.pumpAndSettle();
        await tester.pump(const Duration(milliseconds: 700));
        await tester.pumpAndSettle();

        expect(fetchCount, 2);
        expect(find.text('Dynamic Similar C'), findsOneWidget);
        expect(find.text('ВЫБРАНО · 3'), findsOneWidget);
        expect(find.text('Готово · 3'), findsOneWidget);
      },
    );
  });

  group('Ticket B — Unified «Не предлагать» sheet & Hidden Tracks/Artists dialog', () {
    const sampleTrack = Track(
      source: 'youtube',
      id: 'abc123',
      title: 'Группа крови',
      artist: 'Кино',
      durationSec: 280,
      url: '',
    );

    testWidgets(
      'showDontRecommendSheet bans single track with 0 artist penalty and shows toast',
      (tester) async {
        final trackBanPayloads = <Map<String, dynamic>>[];
        debugWaveBanTrackOverride = (body) async {
          trackBanPayloads.add(body);
          return {
            'ok': true,
            'track_bans': [
              {
                'tk': body['tk'],
                'source': body['source'],
                'id': body['id'],
                'title': body['title'],
                'artist': body['artist'],
              },
            ],
          };
        };

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => showDontRecommendSheet(ctx, sampleTrack),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();

        // Signed out (and no debugWaveBanArtistOverride): only track option is shown
        expect(find.text('Не предлагать этот трек'), findsOneWidget);
        expect(find.text('Не предлагать артиста'), findsNothing);

        await tester.tap(find.byKey(const ValueKey('dont_recommend_track_option')));
        await tester.pumpAndSettle();

        expect(trackBanPayloads.length, 1);
        expect(trackBanPayloads.single['unban'], isFalse);
        expect(waveTrackBans.value.length, 1);
        expect(waveTrackBans.value.single.title, 'Группа крови');
        expect(WaveFeedback.peek(), isEmpty);
        expect(find.text('Трек скрыт из волны: Группа крови'), findsOneWidget);
      },
    );

    testWidgets(
      'showDontRecommendSheet desktop dialog offers both track & artist choices and bans artist when selected',
      (tester) async {
        final artistPayloads = <Map<String, dynamic>>[];
        debugWaveBanArtistOverride = (body) async {
          artistPayloads.add(body);
          return {
            'ok': true,
            'bans': [
              {'ak': 'kino', 'name': 'Кино'},
            ],
          };
        };

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () =>
                      showDontRecommendSheet(ctx, sampleTrack, desktop: true),
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();

        expect(find.text('Не предлагать этот трек'), findsOneWidget);
        expect(find.text('Не предлагать артиста'), findsOneWidget);
        expect(
          find.text('Все треки «Кино» больше не будут попадаться в «Моей волне»'),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const ValueKey('dont_recommend_artist_option')));
        await tester.pumpAndSettle();

        expect(artistPayloads.length, 1);
        expect(artistPayloads.single['artist'], 'Кино');
        expect(artistPayloads.single['unban'], isFalse);
        expect(waveBans.value.single.name, 'Кино');
        expect(find.text('Исполнитель скрыт из волны: Кино'), findsOneWidget);
      },
    );

    testWidgets(
      'showHiddenWaveItemsDialog displays underline tabs Треки & Артисты and restores both',
      (tester) async {
        waveTrackBans.value = const [
          WaveTrackBanEntry(
            tk: 'kino|gruppa krovi',
            source: 'youtube',
            id: 'abc123',
            title: 'Группа крови',
            artist: 'Кино',
          ),
        ];
        waveBans.value = const [
          WaveBanEntry(ak: 'radiohead', name: 'Radiohead'),
        ];
        core.nopeLines.add('youtube:abc123');

        debugWaveBanTrackOverride = (body) async => {
              'ok': true,
              'track_bans': const <Map<String, dynamic>>[],
            };
        debugWaveBanArtistOverride = (body) async => {
              'ok': true,
              'bans': const <Map<String, dynamic>>[],
            };

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () => showHiddenWaveItemsDialog(ctx, desktop: true),
                  child: const Text('Manage'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Manage'));
        await tester.pumpAndSettle();

        expect(find.text('Скрытые треки и артисты'), findsOneWidget);
        expect(find.text('Треки · 1'), findsOneWidget);
        expect(find.text('Артисты · 1'), findsOneWidget);
        expect(find.text('Группа крови'), findsOneWidget);

        // Restore track
        await tester.tap(find.text('Вернуть'));
        await tester.pumpAndSettle();
        expect(find.text('Треки · 0'), findsOneWidget);
        expect(find.text('Список скрытых треков пуст'), findsOneWidget);
        expect(core.nopeLines, isNot(contains('youtube:abc123')));

        // Switch to Artists tab and restore artist
        await tester.tap(find.byKey(const ValueKey('hidden_tab_artists')));
        await tester.pumpAndSettle();
        expect(find.text('Radiohead'), findsOneWidget);

        await tester.tap(find.text('Вернуть'));
        await tester.pumpAndSettle();
        expect(find.text('Артисты · 0'), findsOneWidget);
        expect(waveBans.value, isEmpty);
      },
    );
  });

  group('5-language i18n parity for Tickets A/B & Prefetch keys', () {
    const requiredKeys = <String>[
      'Не предлагать',
      'Не предлагать этот трек',
      'Не предлагать артиста',
      'Скроется только этот трек, остальные треки автора останутся',
      'Все треки «{a}» больше не будут попадаться в «Моей волне»',
      'Трек скрыт из волны: {t}',
      'Трек возвращён в волну: {t}',
      'Исполнитель возвращён в волну: {a}',
      'Скрытые треки',
      'Список скрытых треков пуст',
      'Артисты',
      'Не удалось обновить подписку — попробуй ещё раз',
      'Показать всех ({n})',
      'Свернуть',
      'Предзагрузка следующего трека',
      'Кэширует следующий трек на диск для старта без задержек',
      'Всегда',
      'Только Wi-Fi',
      'Выкл',
      'Знакомое',
      'Знакомые артисты и немного новизны',
      'Настройка волны',
    ];

    test('all required keys exist across en, es, pt_BR, pt_PT with zero Cyrillic leaks', () {
      final cyr = RegExp(r'[А-Яа-яЁё]');
      for (final key in requiredKeys) {
        for (final lang in const ['en', 'es', 'pt_BR', 'pt_PT']) {
          final translated = trForLang(key, lang);
          expect(
            translated,
            isNot(equals(key)),
            reason: 'Missing $lang translation for "$key"',
          );
          expect(
            cyr.hasMatch(translated),
            isFalse,
            reason: 'Cyrillic leak in $lang for "$key": "$translated"',
          );
        }
      }
      // Verify authentic pt_BR vs pt_PT differences
      expect(trForLang('Только Wi-Fi', 'pt_BR'), 'Somente Wi-Fi');
      expect(trForLang('Только Wi-Fi', 'pt_PT'), 'Apenas Wi-Fi');
      expect(
        trForLang('Предзагрузка следующего трека', 'pt_BR'),
        'Pré-carregar próxima faixa',
      );
      expect(
        trForLang('Предзагрузка следующего трека', 'pt_PT'),
        'Pré-carregar faixa seguinte',
      );
    });
  });
}
