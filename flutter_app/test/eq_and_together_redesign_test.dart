import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:poly_music/audio.dart';
import 'package:poly_music/eq_ui.dart';
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/together.dart' show TogetherLobbyHero;

class _FakeEqBand implements AndroidEqualizerBand {
  _FakeEqBand(this.index, this.centerFrequency);

  @override
  final int index;

  @override
  final double centerFrequency;

  @override
  double get lowerFrequency => centerFrequency * 0.7;

  @override
  double get upperFrequency => centerFrequency * 1.4;

  double _gain = 0.0;
  final _ctrl = StreamController<double>.broadcast();

  @override
  double get gain => _gain;

  @override
  Stream<double> get gainStream => _ctrl.stream;

  @override
  Future<void> setGain(double gain) async {
    _gain = gain;
    _ctrl.add(gain);
  }

  Future<void> dispose() => _ctrl.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeEqParams implements AndroidEqualizerParameters {
  _FakeEqParams(this.bands);

  @override
  final List<AndroidEqualizerBand> bands;

  @override
  double get minDecibels => -12.0;

  @override
  double get maxDecibels => 12.0;
}

class _FakeEqAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler
    implements PolyAudioHandler {
  _FakeEqAudioHandler(this._currentTrack) {
    if (_currentTrack != null) {
      mediaItem.add(toItem(_currentTrack!));
    }
  }

  Track? _currentTrack;
  List<double> _universal = <double>[0.0, 0.0, 0.0];
  final Map<String, List<double>> _overrides = <String, List<double>>{};

  @override
  final ValueNotifier<int> eqVersion = ValueNotifier<int>(0);

  @override
  Track? get current => _currentTrack;

  void switchTrack(Track? next) {
    _currentTrack = next;
    mediaItem.add(next == null ? null : toItem(next));
    eqVersion.value++;
  }

  @override
  bool hasTrackEq(Track? track) =>
      track != null && _overrides.containsKey(trackEqKey(track));

  @override
  List<double> universalEqGains(int bandCount) => List<double>.generate(
        bandCount,
        (i) => i < _universal.length ? _universal[i] : 0.0,
        growable: false,
      );

  @override
  List<double>? trackEqGains(Track? track, int bandCount) {
    if (track == null) return null;
    final src = _overrides[trackEqKey(track)];
    if (src == null) return null;
    return List<double>.generate(
      bandCount,
      (i) => i < src.length ? src[i] : 0.0,
      growable: false,
    );
  }

  @override
  Future<void> setUniversalEqGains(List<double> gains) async {
    _universal = List<double>.of(gains);
    eqVersion.value++;
  }

  @override
  Future<void> setTrackEqGains(Track track, List<double> gains) async {
    _overrides[trackEqKey(track)] = List<double>.of(gains);
    eqVersion.value++;
  }

  @override
  Future<void> clearTrackEq(Track track) async {
    _overrides.remove(trackEqKey(track));
    eqVersion.value++;
  }

  void dispose() {
    eqVersion.dispose();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Track _track(String id, String title) => Track(
      source: 'soundcloud',
      id: id,
      title: title,
      artist: 'Test Artist',
      artwork: null,
      durationSec: 180,
      url: 'http://127.0.0.1:9999/$id',
    );

void main() {
  group('Per-track EQ codec & resolution', () {
    test('encode/decode round-trips valid entries and ignores malformed data', () {
      final raw = encodeTrackEqOverridesJson({
        'soundcloud:11': [6.123, -3.456, 0.0],
        'youtube:abc': [50.0, -50.0, 2.5],
      });
      final decoded = decodeTrackEqOverridesJson(raw);
      expect(decoded['soundcloud:11'], [6.12, -3.46, 0.0]);
      expect(decoded['youtube:abc'], [24.0, -24.0, 2.5]);

      final bad = decodeTrackEqOverridesJson(
        '{"": [1,2], "ok:1": [1, 2], "bad:2": "nope", "bad:3": []}',
      );
      expect(bad.keys.toList(), ['ok:1']);
      expect(decodeTrackEqOverridesJson('not-json'), isEmpty);
    });

    test('resolveEffectiveEqGains prioritizes track override over universal', () {
      final t1 = _track('1', 'Track One');
      final t2 = _track('2', 'Track Two');
      final overrides = <String, List<double>>{
        trackEqKey(t1): [6.0, 2.0, -3.0],
      };
      final universal = <double>[1.0, 1.0, 1.0];

      expect(
        resolveEffectiveEqGains(
          track: t1,
          universal: universal,
          overrides: overrides,
          bandCount: 3,
        ),
        [6.0, 2.0, -3.0],
      );
      expect(
        resolveEffectiveEqGains(
          track: t2,
          universal: universal,
          overrides: overrides,
          bandCount: 3,
        ),
        [1.0, 1.0, 1.0],
      );
      expect(
        resolveEffectiveEqGains(
          track: t2,
          universal: null,
          overrides: overrides,
          bandCount: 5,
        ),
        [0.0, 0.0, 0.0, 0.0, 0.0],
      );
    });
  });

  group('Redesigned EQ UI', () {
    testWidgets(
      'renders 3x2 preset cards and isolates per-track preset from universal',
      (tester) async {
        final t1 = _track('101', 'Midnight Drive');
        final t2 = _track('202', 'Acoustic Rain');
        final handler = _FakeEqAudioHandler(t1);
        final bands = [
          _FakeEqBand(0, 150.0),
          _FakeEqBand(1, 1000.0),
          _FakeEqBand(2, 6000.0),
        ];
        final params = _FakeEqParams(bands);
        addTearDown(() async {
          handler.dispose();
          for (final b in bands) {
            await b.dispose();
          }
        });

        await tester.binding.setSurfaceSize(const Size(600, 760));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: PolyEqualizerPanel(
                  handler: handler,
                  eq: null,
                  params: params,
                  onClose: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // All 6 presets visible inside the 3x2 EqPresetCardGrid with zero overflow.
        final gridFinder = find.byType(EqPresetCardGrid);
        expect(gridFinder, findsOneWidget);
        for (final spec in kEqPresetSpecs) {
          expect(
            find.descendant(of: gridFinder, matching: find.text(spec.label)),
            findsOneWidget,
          );
        }
        final r1y0 = tester
            .getTopLeft(
              find.descendant(of: gridFinder, matching: find.text('Без эффектов')),
            )
            .dy;
        final r1y2 = tester
            .getTopLeft(
              find.descendant(of: gridFinder, matching: find.text('Вокал')),
            )
            .dy;
        final r2y0 = tester
            .getTopLeft(
              find.descendant(of: gridFinder, matching: find.text('Высокие')),
            )
            .dy;
        final r2y2 = tester
            .getTopLeft(
              find.descendant(of: gridFinder, matching: find.text('Электроника')),
            )
            .dy;
        expect((r1y0 - r1y2).abs(), lessThan(1.0));
        expect((r2y0 - r2y2).abs(), lessThan(1.0));
        expect(r2y0, greaterThan(r1y0));
        expect(find.text('Для всех треков'), findsOneWidget);
        expect(find.text('Для этого трека'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Apply «Бас» to Universal EQ.
        await tester.tap(
          find.descendant(of: gridFinder, matching: find.text('Бас')),
        );
        await tester.pumpAndSettle();
        expect(handler.universalEqGains(3).first, greaterThan(4.0));
        expect(handler.hasTrackEq(t1), isFalse);

        // Switch to Per-Track mode and apply «Вокал» ONLY to t1.
        await tester.tap(find.text('Для этого трека'));
        await tester.pumpAndSettle();
        expect(find.text('Midnight Drive'), findsOneWidget);

        await tester.tap(
          find.descendant(of: gridFinder, matching: find.text('Вокал')),
        );
        await tester.pumpAndSettle();
        expect(handler.hasTrackEq(t1), isTrue);
        expect(handler.trackEqGains(t1, 3)![1], greaterThan(4.0));
        // Universal gains remain untouched («Бас»).
        expect(handler.universalEqGains(3).first, greaterThan(4.0));
        expect(find.text('Свой пресет'), findsOneWidget);

        // Switching to t2 updates the panel live and shows «Общий звук».
        handler.switchTrack(t2);
        await tester.pumpAndSettle();
        expect(find.text('Acoustic Rain'), findsOneWidget);
        expect(find.text('Общий звук'), findsOneWidget);
        expect(handler.hasTrackEq(t2), isFalse);

        // Switch back to t1 and clear its individual override.
        handler.switchTrack(t1);
        await tester.pumpAndSettle();
        expect(find.text('Убрать для трека'), findsOneWidget);
        await tester.tap(find.text('Убрать для трека'));
        await tester.pumpAndSettle();
        expect(handler.hasTrackEq(t1), isFalse);
      },
    );

    testWidgets('compact mobile EQ panel renders cleanly on narrow viewport', (
      tester,
    ) async {
      final t1 = _track('303', 'Compact Track');
      final handler = _FakeEqAudioHandler(t1);
      final bands = [
        _FakeEqBand(0, 60.0),
        _FakeEqBand(1, 230.0),
        _FakeEqBand(2, 910.0),
        _FakeEqBand(3, 3600.0),
        _FakeEqBand(4, 14000.0),
      ];
      final params = _FakeEqParams(bands);
      addTearDown(() async {
        handler.dispose();
        for (final b in bands) {
          await b.dispose();
        }
      });

      await tester.binding.setSurfaceSize(const Size(360, 740));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(14),
              child: PolyEqualizerPanel(
                handler: handler,
                eq: null,
                params: params,
                compact: true,
                onClose: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Электроника'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'opens immediately with virtual bands even when hardware params are null (idle/paused start)',
      (tester) async {
        final t1 = _track('404', 'Paused Restored Track');
        final handler = _FakeEqAudioHandler(t1);
        addTearDown(handler.dispose);

        await tester.binding.setSurfaceSize(const Size(560, 720));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(useMaterial3: true),
            home: Scaffold(
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: PolyEqualizerPanel(
                  handler: handler,
                  eq: null,
                  params: null,
                  onClose: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Эквалайзер сейчас недоступен.'), findsNothing);
        expect(find.byType(EqPresetCardGrid), findsOneWidget);
        expect(find.text('Глубокий низ'), findsOneWidget);
        expect(find.text('Чистый голос'), findsOneWidget);
        expect(find.text('+12'), findsOneWidget);
        expect(find.text('-12'), findsOneWidget);

        await tester.tap(
          find.descendant(
            of: find.byType(EqPresetCardGrid),
            matching: find.text('Рок'),
          ),
        );
        await tester.pumpAndSettle();
        expect(handler.universalEqGains(3).first, greaterThan(3.0));
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Redesigned TogetherLobbyHero', () {
    testWidgets('renders spatial wave stage, unified dock, and code join without overflow', (
      tester,
    ) async {
      var created = 0;
      String? joinedCode;

      // Desktop modal dialog width (460px)
      await tester.binding.setSurfaceSize(const Size(460, 560));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 460,
                child: TogetherLobbyHero(
                  busy: false,
                  inDialog: true,
                  onCreate: () => created++,
                  onJoinCode: (code) => joinedCode = code,
                  onClose: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Слушать вместе'), findsOneWidget);
      expect(find.text('Синхронно'), findsOneWidget);
      expect(find.text('Очередь'), findsOneWidget);
      expect(find.text('Живой чат'), findsOneWidget);
      expect(find.text('Создать комнату'), findsOneWidget);

      // Verify all three dock items sit on the exact same horizontal row.
      final y1 = tester.getTopLeft(find.text('Синхронно')).dy;
      final y2 = tester.getTopLeft(find.text('Очередь')).dy;
      final y3 = tester.getTopLeft(find.text('Живой чат')).dy;
      expect((y1 - y2).abs(), lessThan(1.0));
      expect((y2 - y3).abs(), lessThan(1.0));

      await tester.tap(find.text('Создать комнату'));
      await tester.pump();
      expect(created, 1);

      await tester.enterText(find.byType(TextField), 'ab12cd');
      await tester.tap(find.text('Войти'));
      await tester.pump();
      expect(joinedCode, 'AB12CD');
      expect(tester.takeException(), isNull);

      // Narrow mobile sheet width (340px)
      await tester.binding.setSurfaceSize(const Size(340, 680));
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: TogetherLobbyHero(
                busy: false,
                inDialog: false,
                onCreate: () => created++,
                onJoinCode: (code) => joinedCode = code,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}
