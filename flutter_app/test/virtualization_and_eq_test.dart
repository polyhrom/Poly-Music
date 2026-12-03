import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:poly_music/audio.dart';
import 'package:poly_music/desktop/desktop_side_panel.dart';
import 'package:poly_music/desktop/desktop_theme_tokens.dart';
import 'package:poly_music/library_page.dart';
import 'package:poly_music/main.dart' show TrackGroup, audio;
import 'package:poly_music/src/rust/api/core.dart';

class _FakePlayer implements AudioPlayer, PolyPlayerView {
  final StreamController<bool> _playCtrl = StreamController<bool>.broadcast();
  final StreamController<int?> _idxCtrl = StreamController<int?>.broadcast();
  final StreamController<Duration> _posCtrl = StreamController<Duration>.broadcast();
  final StreamController<Duration?> _durCtrl = StreamController<Duration?>.broadcast();
  final StreamController<LoopMode> _loopCtrl = StreamController<LoopMode>.broadcast();

  bool _playing = true;

  @override
  bool get playing => _playing;

  @override
  Stream<bool> get playingStream => _playCtrl.stream;

  @override
  int? get currentIndex => 0;

  @override
  Stream<int?> get currentIndexStream => _idxCtrl.stream;

  @override
  Duration get position => const Duration(seconds: 12);

  @override
  Stream<Duration> get positionStream => _posCtrl.stream;

  @override
  Duration? get duration => const Duration(seconds: 180);

  @override
  Stream<Duration?> get durationStream => _durCtrl.stream;

  @override
  Duration get bufferedPosition => const Duration(seconds: 60);

  @override
  double get speed => 1.0;

  @override
  LoopMode get loopMode => LoopMode.off;

  @override
  Stream<LoopMode> get loopModeStream => _loopCtrl.stream;

  @override
  ProcessingState get processingState => ProcessingState.ready;

  @override
  bool get hasNext => true;

  @override
  bool get hasPrevious => false;

  void setPlaying(bool v) {
    _playing = v;
    _playCtrl.add(v);
  }

  @override
  Future<void> play() async => setPlaying(true);

  @override
  Future<void> pause() async => setPlaying(false);

  @override
  Future<void> stop() async => setPlaying(false);

  @override
  Future<void> seek(Duration? position, {int? index}) async {}

  Future<void> close() async {
    await _playCtrl.close();
    await _idxCtrl.close();
    await _posCtrl.close();
    await _durCtrl.close();
    await _loopCtrl.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler
    implements PolyAudioHandler {
  _FakeAudioHandler(List<Track> initial) : tracks = List<Track>.of(initial) {
    final items = tracks.map(toItem).toList();
    queue.add(items);
    if (items.isNotEmpty) {
      mediaItem.add(items.first);
    }
    playbackState.add(
      PlaybackState(
        playing: true,
        processingState: AudioProcessingState.ready,
        queueIndex: 0,
      ),
    );
  }

  final _FakePlayer _player = _FakePlayer();

  @override
  PolyPlayerView get player => _player;

  @override
  List<Track> tracks;

  @override
  Track? get current => tracks.isNotEmpty ? tracks.first : null;

  @override
  bool isWave = false;

  @override
  final ValueNotifier<bool> shuffleOn = ValueNotifier<bool>(false);

  @override
  final ValueNotifier<double> masterVolume = ValueNotifier<double>(1.0);

  @override
  final ValueNotifier<bool> muted = ValueNotifier<bool>(false);

  @override
  Future<void> play() async {
    _player.setPlaying(true);
    playbackState.add(playbackState.value.copyWith(playing: true));
  }

  @override
  Future<void> pause() async {
    _player.setPlaying(false);
    playbackState.add(playbackState.value.copyWith(playing: false));
  }

  @override
  Future<void> stop() async {
    _player.setPlaying(false);
    playbackState.add(
      playbackState.value.copyWith(
        playing: false,
        processingState: AudioProcessingState.idle,
      ),
    );
  }

  Future<void> dispose() async {
    shuffleOn.dispose();
    masterVolume.dispose();
    muted.dispose();
    await _player.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

List<Track> _makeTracks(int count) => [
      for (var i = 0; i < count; i++)
        Track(
          source: 'soundcloud',
          id: 'track_$i',
          title: 'Track #$i',
          artist: 'Artist $i',
          artwork: null,
          durationSec: 185,
          url: 'http://127.0.0.1:9999/t/$i',
        ),
    ];

void main() {
  testWidgets(
    'Ticket #8: DesktopSidePanel queue equalizer stops animating immediately on pause',
    (tester) async {
      final tracks = _makeTracks(5);
      final fake = _FakeAudioHandler(tracks);
      audio = fake;
      addTearDown(fake.dispose);

      final nav = DesktopNavController();
      nav.setSideMode(DesktopSideMode.queue);
      addTearDown(nav.dispose);

      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.centerRight,
              child: DesktopSidePanel(nav: nav),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.byKey(const ValueKey<String>('queue_eq_active')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('queue_eq_paused')), findsNothing);

      // Pause playback -> equalizer bars MUST freeze immediately.
      await fake.pause();
      await tester.pump();

      expect(find.byKey(const ValueKey<String>('queue_eq_active')), findsNothing);
      expect(find.byKey(const ValueKey<String>('queue_eq_paused')), findsOneWidget);

      // Resume playback -> equalizer bars animate again.
      await fake.play();
      await tester.pump();

      expect(find.byKey(const ValueKey<String>('queue_eq_active')), findsOneWidget);
      expect(find.byKey(const ValueKey<String>('queue_eq_paused')), findsNothing);

      // Stop playback -> equalizer bars freeze again.
      await fake.stop();
      await tester.pump();

      expect(find.byKey(const ValueKey<String>('queue_eq_active')), findsNothing);
      expect(find.byKey(const ValueKey<String>('queue_eq_paused')), findsOneWidget);
    },
  );

  testWidgets(
    'Virtualization: TrackGroup(sliver: true) with 2000 tracks builds only visible window',
    (tester) async {
      final tracks = _makeTracks(2000);
      final fake = _FakeAudioHandler(tracks.take(2).toList());
      audio = fake;
      addTearDown(fake.dispose);

      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final controller = ScrollController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              controller: controller,
              scrollCacheExtent: const ScrollCacheExtent.pixels(450.0),
              slivers: [
                TrackGroup(
                  sliver: true,
                  tracks: tracks,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      // Track #0 is visible, Track #1000 is NOT built at all.
      expect(find.text('Track #0'), findsOneWidget);
      expect(find.text('Track #1000'), findsNothing);

      // Count total built track rows in the widget tree (must be tiny, not 2000!).
      final initialMounted = find
          .byWidgetPredicate(
            (w) => w is Text && (w.data?.startsWith('Track #') ?? false),
          )
          .evaluate()
          .length;
      expect(initialMounted, greaterThan(5));
      expect(initialMounted, lessThan(40));

      // Jump deep into the list (~row 1000) — O(1) via SliverFixedExtentList.
      controller.jumpTo(71.0 * 1000);
      await tester.pump();

      expect(find.text('Track #0'), findsNothing);
      final deepMounted = find
          .byWidgetPredicate(
            (w) => w is Text && (w.data?.startsWith('Track #') ?? false),
          )
          .evaluate()
          .length;
      expect(deepMounted, greaterThan(5));
      expect(deepMounted, lessThan(45));
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Text &&
              w.data != null &&
              w.data!.startsWith('Track #100'),
        ),
        findsWidgets,
      );
    },
  );

  testWidgets(
    'Virtualization: FavoritesPage with 2000 tracks virtualizes rows on phone viewport',
    (tester) async {
      final tracks = _makeTracks(2000);
      final fake = _FakeAudioHandler(tracks.take(2).toList());
      audio = fake;
      addTearDown(fake.dispose);

      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: FavoritesPage(
            favoritesLoader: () async => tracks,
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Track #0'), findsAtLeastNWidgets(1));
      expect(find.text('Track #1'), findsOneWidget);
      expect(find.text('Track #1500'), findsNothing);

      final mountedRows = find
          .byWidgetPredicate(
            (w) => w is Text && (w.data?.startsWith('Track #') ?? false),
          )
          .evaluate()
          .length;
      expect(mountedRows, greaterThan(2));
      expect(mountedRows, lessThan(40));
    },
  );
}
