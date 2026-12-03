import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:poly_music/anim_settings.dart';
import 'package:poly_music/artist_page.dart';
import 'package:poly_music/desktop/win_platform_service.dart';
import 'package:poly_music/search_extras.dart';
import 'package:poly_music/silk_wave.dart';
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/updater.dart';

Track _sampleTrack({
  String title = 'Телепорт',
  String artist = 'Иван Дорн',
  String? artwork = 'https://example.com/cover.jpg',
}) =>
    Track(
      id: 'trk-1',
      source: 'youtube',
      title: title,
      artist: artist,
      durationSec: 245,
      artwork: artwork,
      url: 'https://example.com/track/1',
    );

void main() {
  tearDown(() {
    animQuality.value = AnimationQuality.smooth;
    animPausePolicy.value = AnimPausePolicy.unfocused;
    WinPlatformService.instance.debugResetWindowState();
    DesktopWaveBridge.clear();
    AppUpdater.instance.debugResetRelaunchHooks();
    AppUpdater.instance.available = null;
    AppUpdater.instance.floatingDismissed = false;
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('LyricHitCard places compact cover on the left, omits lyric quote & kicker, and toggles play/menu', (tester) async {
    var playTaps = 0;
    var menuTaps = 0;
    var playing = false;

    await tester.binding.setSurfaceSize(const Size(920, 420));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    Widget buildHost() => MaterialApp(
      theme: ThemeData.dark(useMaterial3: true),
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: 860,
            child: LyricHitCard(
              track: _sampleTrack(),
              line: 'Я придумал телепорт, время non-stop',
              query: 'я придумал телефон время',
              isPlayingOverride: playing,
              onPlayTap: () => playTaps++,
              onMenuTap: () => menuTaps++,
            ),
          ),
        ),
      ),
    );

    await tester.pumpWidget(buildHost());
    await tester.pump();

    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    expect(find.byIcon(Icons.pause_rounded), findsNothing);
    expect(find.text('Телепорт'), findsOneWidget);
    expect(find.text('Иван Дорн'), findsOneWidget);

    // Kicker and lyric quote line are intentionally omitted.
    expect(find.textContaining('строчка'), findsNothing);
    expect(find.textContaining('non-stop'), findsNothing);

    // Cover is slightly smaller (58px desktop) and positioned left of title.
    final coverLeft = tester.getTopLeft(find.byIcon(Icons.music_note_rounded)).dx;
    final titleLeft = tester.getTopLeft(find.text('Телепорт')).dx;
    final playLeft = tester.getTopLeft(find.byIcon(Icons.play_arrow_rounded)).dx;
    expect(coverLeft, lessThan(titleLeft));
    expect(titleLeft, lessThan(playLeft));

    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pump();
    expect(playTaps, 1);

    await tester.tap(find.byIcon(Icons.more_vert_rounded));
    await tester.pump();
    expect(menuTaps, 1);

    playing = true;
    await tester.pumpWidget(buildHost());
    await tester.pump();
    expect(find.byIcon(Icons.pause_rounded), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow_rounded), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ArtistHit uses borderless full-width silk spotlight with circular left avatar on desktop & mobile', (tester) async {
    var openTaps = 0;
    var playTaps = 0;
    final sampleArtist = Artist(
      name: 'Телепорт',
      avatar: 'https://example.com/artist.jpg',
      followers: '24',
      tracks: [_sampleTrack()],
    );

    await tester.binding.setSurfaceSize(const Size(920, 420));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(20),
            child: ArtistHit(
              artist: sampleArtist,
              source: 'youtube',
              onTapOverride: () => openTaps++,
              onPlayOverride: () => playTaps++,
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(SearchSpotlightCard), findsOneWidget);
    expect(find.byType(ClipOval), findsOneWidget);
    expect(find.text('Телепорт'), findsOneWidget);
    expect(find.textContaining('YouTube Music'), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
    expect(tester.getSize(find.byType(SearchSpotlightCard)).width, greaterThan(800));

    await tester.tap(find.text('Телепорт'));
    await tester.pump();
    expect(openTaps, 1);

    await tester.tap(find.byIcon(Icons.play_arrow_rounded));
    await tester.pump();
    expect(playTaps, 1);

    // Narrow mobile without tracks shows clean chevron without overflow.
    await tester.binding.setSurfaceSize(const Size(320, 640));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: MediaQuery(
          data: const MediaQueryData(
            size: Size(320, 640),
            textScaler: TextScaler.linear(1.35),
          ),
          child: Scaffold(
            body: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: ArtistHit(
                artist: Artist(
                  name: 'Очень Длинное Имя Исполнителя Для Проверки',
                  avatar: null,
                  followers: '12500',
                  tracks: const [],
                ),
                source: 'soundcloud',
                onTapOverride: () => openTaps++,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.byIcon(Icons.chevron_right_rounded), findsOneWidget);
    expect(find.byIcon(Icons.play_arrow_rounded), findsNothing);
    expect(tester.takeException(), isNull);
  });

  test('AnimPausePolicy controls WinPlatformService.shouldRunAmbientMotion cleanly', () async {
    expect(parseAnimPausePolicy(null), AnimPausePolicy.unfocused);
    expect(parseAnimPausePolicy('minimized'), AnimPausePolicy.minimized);
    expect(parseAnimPausePolicy('never'), AnimPausePolicy.never);

    final win = WinPlatformService.instance;
    win.debugResetWindowState();

    // Unfocused but visible:
    await win.debugHandleMethodCall(
      const MethodCall('onWindowStateChanged', {
        'maximized': false,
        'minimized': false,
        'focused': false,
      }),
    );
    animPausePolicy.value = AnimPausePolicy.unfocused;
    expect(win.shouldRunAmbientMotion, isFalse);

    animPausePolicy.value = AnimPausePolicy.minimized;
    expect(win.shouldRunAmbientMotion, isTrue);

    animPausePolicy.value = AnimPausePolicy.never;
    expect(win.shouldRunAmbientMotion, isTrue);

    // Minimized:
    await win.debugHandleMethodCall(
      const MethodCall('onWindowStateChanged', {
        'maximized': false,
        'minimized': true,
        'focused': false,
      }),
    );
    animPausePolicy.value = AnimPausePolicy.minimized;
    expect(win.shouldRunAmbientMotion, isFalse);

    animPausePolicy.value = AnimPausePolicy.never;
    expect(win.shouldRunAmbientMotion, isTrue);
  });

  testWidgets('DesktopCrossPaneSilkWaveOverlay & FloatingUpdateBar render cleanly without overflow', (tester) async {
    DesktopWaveBridge.publish(
      const DesktopWaveBridgeMetrics(
        top: 120,
        height: 96,
        centerLeft: 240,
        centerRight: 960,
        visibilityAlpha: 1.0,
        boosted: true,
      ),
    );

    await tester.binding.setSurfaceSize(const Size(1200, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: const Scaffold(
          body: Stack(
            fit: StackFit.expand,
            children: [
              DesktopCrossPaneSilkWaveOverlay(isHomeTab: true),
            ],
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(PolySilkWave), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Android FloatingUpdateBar displays live progress during background OTA download.
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      AppUpdater.instance.available = const ResolvedPlatformRelease(
        versionCode: 2114,
        versionName: '1.4.88',
        notes: '',
        url: '/download/poly-music-1.4.88.apk',
        sha256: '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
        channel: 'beta',
        kind: UpdateArtifactKind.androidApk,
      );
      AppUpdater.instance.stage = UpdateStage.downloading;
      AppUpdater.instance.progress = 0.42;

      await tester.binding.setSurfaceSize(const Size(360, 640));
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(useMaterial3: true),
          home: const Scaffold(
            bottomNavigationBar: FloatingUpdateBar(),
          ),
        ),
      );
      await tester.pump();

      expect(find.textContaining('1.4.88'), findsOneWidget);
      expect(find.textContaining('42%'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
