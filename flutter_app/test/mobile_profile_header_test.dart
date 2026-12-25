import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart' show LoopMode, ProcessingState;
import 'package:poly_music/api.dart';
import 'package:poly_music/audio.dart' show PolyAudioHandler, PolyPlayerView, RoomLink;
import 'package:poly_music/i18n.dart';
import 'package:poly_music/main.dart' show audio;
import 'package:poly_music/profile_model.dart';
import 'package:poly_music/profile_page.dart' show ProfilePage, resetOwnProfileMemoryCache;
import 'package:poly_music/profile_view.dart';
import 'package:poly_music/src/rust/api/core.dart';
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart';
import 'package:poly_music/web_core.dart';

class _FakePlayerView implements PolyPlayerView {
  final StreamController<bool> _playing = StreamController<bool>.broadcast();
  final StreamController<Duration> _pos = StreamController<Duration>.broadcast();

  @override
  bool get playing => false;

  @override
  Stream<bool> get playingStream => _playing.stream;

  @override
  Stream<Duration> get positionStream => _pos.stream;

  @override
  Duration get position => Duration.zero;

  @override
  Duration? get duration => const Duration(minutes: 3);

  @override
  Duration get bufferedPosition => Duration.zero;

  @override
  int? get currentIndex => 0;

  @override
  double get speed => 1.0;

  @override
  LoopMode get loopMode => LoopMode.off;

  @override
  ProcessingState get processingState => ProcessingState.ready;

  @override
  bool get hasNext => false;

  @override
  bool get hasPrevious => false;

  void dispose() {
    _playing.close();
    _pos.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _FakeAudioHandler extends BaseAudioHandler implements PolyAudioHandler {
  @override
  final _FakePlayerView player = _FakePlayerView();

  @override
  Track? get current => null;

  @override
  List<Track> get tracks => const [];

  @override
  RoomLink? get room => null;

  @override
  DateTime? get sleepAt => null;

  @override
  int? get sleepAfterTracks => null;

  @override
  bool get isWave => false;

  void dispose() {
    player.dispose();
    mediaItem.close();
    queue.close();
    playbackState.close();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

class _StubCore extends WebRustCore {}

void main() {
  late _FakeAudioHandler fakeAudio;

  setUpAll(() {
    RustLib.initMock(api: _StubCore());
  });

  setUp(() {
    fakeAudio = _FakeAudioHandler();
    audio = fakeAudio;
    appLang.value = 'ru';
    themePreset.value = flowDarkPresetId;
    resetOwnProfileMemoryCache();
  });

  tearDown(() {
    Api.instance.account.value = null;
    resetOwnProfileMemoryCache();
    appLang.value = 'ru';
    themePreset.value = flowDarkPresetId;
    fakeAudio.dispose();
  });

  test('Mobile profile header i18n keys exist across all 5 languages', () {
    const keys = ['Ещё', 'Поделиться', 'Редактировать', 'Готово', 'Настройки'];
    for (final lang in kSupportedLanguages) {
      appLang.value = lang.code;
      for (final key in keys) {
        final translated = tr(key);
        expect(translated.trim(), isNotEmpty, reason: 'Missing $key for ${lang.code}');
        if (lang.code != 'ru') {
          expect(
            translated,
            isNot(equals(key)),
            reason: 'Untranslated key $key for ${lang.code}',
          );
        }
      }
    }
  });

  testWidgets('Portrait ProfilePage (Flow Matrix): ⋯ + ⚙ -> Edit mode -> 1-tap Done exit', (tester) async {
    tester.view.devicePixelRatio = 2.0;
    tester.view.physicalSize = const Size(390 * 2, 844 * 2);
    addTearDown(tester.view.reset);

    Api.instance.account.value = Account(const {
      'id': 42,
      'username': 'polyhrom',
      'display_name': 'Polyhrom',
    });

    final theme = resolveAppTheme(presetId: flowDarkPresetId, accentId: themeAccent.value);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        darkTheme: theme,
        themeMode: ThemeMode.dark,
        home: const Scaffold(body: ProfilePage()),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    // View mode: ONLY ⋯ + ⚙, zero standalone Edit/Share buttons.
    final moreBtn = find.byKey(const ValueKey('profile_more_btn'));
    expect(moreBtn, findsOneWidget);
    expect(find.byIcon(Icons.more_horiz_rounded), findsOneWidget);
    expect(find.byIcon(Icons.settings_rounded), findsOneWidget);
    expect(find.byIcon(Icons.edit_rounded), findsNothing);
    expect(find.byIcon(Icons.share_rounded), findsNothing);
    expect(find.text('Изменить'), findsNothing);

    // Tap ⋯ -> Flow monochrome dark modal bottom sheet (#08080A, top 24px radius, hairline border).
    await tester.tap(moreBtn);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('profile_more_share_tile')), findsOneWidget);
    expect(find.byKey(const ValueKey('profile_more_edit_tile')), findsOneWidget);
    expect(find.text('Поделиться'), findsOneWidget);
    expect(find.text('Редактировать'), findsOneWidget);

    final sheet = tester.widget<BottomSheet>(find.byType(BottomSheet));
    expect(sheet.backgroundColor, const Color(0xFF08080A));
    expect(sheet.showDragHandle, isTrue);
    final shape = sheet.shape as RoundedRectangleBorder;
    expect(shape.borderRadius, const BorderRadius.vertical(top: Radius.circular(24)));
    expect(shape.side.width, 1.0);

    // Tap Редактировать -> closes sheet & enters edit mode (✓ Готово + Имя и ник, NO Тема in Flow Matrix).
    await tester.tap(find.byKey(const ValueKey('profile_more_edit_tile')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('profile_more_btn')), findsNothing);
    expect(find.byIcon(Icons.check_rounded), findsOneWidget);
    expect(find.text('Готово'), findsOneWidget);
    expect(find.text('Имя и ник'), findsOneWidget);
    expect(find.byIcon(Icons.palette_rounded), findsNothing);
    expect(find.text('Тема'), findsNothing);
    expect(find.byIcon(Icons.settings_rounded), findsOneWidget);

    // Tap Готово -> 1-tap exit back to minimalist ⋯ + ⚙ view header.
    await tester.tap(find.text('Готово'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('profile_more_btn')), findsOneWidget);
    expect(find.byIcon(Icons.more_horiz_rounded), findsOneWidget);
    expect(find.byIcon(Icons.settings_rounded), findsOneWidget);
    expect(find.text('Готово'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Portrait ProfilePage (Flow Paper): light #FFFFFF sheet & Share action works', (tester) async {
    tester.view.devicePixelRatio = 2.0;
    tester.view.physicalSize = const Size(390 * 2, 844 * 2);
    addTearDown(tester.view.reset);

    themePreset.value = flowLightPresetId;
    // Empty username triggers in-app snackbar inside shareOwn(), verifying invocation safely.
    Api.instance.account.value = Account(const {
      'id': 0,
      'display_name': 'Paper User',
    });

    final theme = resolveAppTheme(presetId: flowLightPresetId, accentId: themeAccent.value);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        themeMode: ThemeMode.light,
        home: const Scaffold(body: ProfilePage()),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    await tester.tap(find.byKey(const ValueKey('profile_more_btn')));
    await tester.pumpAndSettle();

    final sheet = tester.widget<BottomSheet>(find.byType(BottomSheet));
    expect(sheet.backgroundColor, const Color(0xFFFFFFFF));

    await tester.tap(find.byKey(const ValueKey('profile_more_share_tile')));
    await tester.pumpAndSettle();

    // Sheet closed and shareOwn ran.
    expect(find.byKey(const ValueKey('profile_more_share_tile')), findsNothing);
    expect(
      find.text('Задай ник в «Изменить» → «Имя и ник», чтобы делиться профилем'),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('Landscape ProfileView (800x360): ⋯ menu -> Share & Edit -> Done exit (and no Тема in Flow)', (tester) async {
    tester.view.devicePixelRatio = 2.0;
    tester.view.physicalSize = const Size(800 * 2, 360 * 2);
    addTearDown(tester.view.reset);

    final demo = Profile.demo(images: false);
    var shareCount = 0;
    var settingsCount = 0;
    var editing = false;

    final theme = resolveAppTheme(presetId: flowDarkPresetId, accentId: themeAccent.value);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        darkTheme: theme,
        themeMode: ThemeMode.dark,
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => ProfileView(
              profile: demo,
              own: true,
              editing: editing,
              onShare: () => shareCount++,
              onEdit: () => setState(() => editing = !editing),
              onEditName: () {},
              onEditTheme: () {},
              onOpenSettings: () => settingsCount++,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Landscape own view mode: ⋯ + ⚙ only, no standalone Edit or Share.
    expect(find.byKey(const ValueKey('profile_more_btn')), findsOneWidget);
    expect(find.byIcon(Icons.more_horiz_rounded), findsOneWidget);
    expect(find.byIcon(Icons.settings_rounded), findsOneWidget);
    expect(find.byIcon(Icons.edit_rounded), findsNothing);
    expect(find.byIcon(Icons.share_rounded), findsNothing);

    // Settings still works.
    await tester.tap(find.byIcon(Icons.settings_rounded));
    await tester.pump();
    expect(settingsCount, 1);

    // ⋯ -> Поделиться invokes onShare and closes sheet.
    await tester.tap(find.byKey(const ValueKey('profile_more_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('profile_more_share_tile')));
    await tester.pumpAndSettle();
    expect(shareCount, 1);
    expect(editing, isFalse);

    // ⋯ -> Редактировать enters edit mode: ✓ Готово + Имя и ник, NO Тема in Flow Matrix.
    await tester.tap(find.byKey(const ValueKey('profile_more_btn')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('profile_more_edit_tile')));
    await tester.pumpAndSettle();

    expect(editing, isTrue);
    expect(find.byKey(const ValueKey('profile_more_btn')), findsNothing);
    expect(find.byIcon(Icons.check_rounded), findsOneWidget);
    expect(find.text('Готово'), findsOneWidget);
    expect(find.byIcon(Icons.badge_rounded), findsOneWidget);
    expect(find.byIcon(Icons.palette_rounded), findsNothing);

    // 1-tap Done exit back to ⋯ + ⚙.
    await tester.tap(find.text('Готово'));
    await tester.pumpAndSettle();

    expect(editing, isFalse);
    expect(find.byKey(const ValueKey('profile_more_btn')), findsOneWidget);
    expect(find.byIcon(Icons.settings_rounded), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Visitor ProfileView remains untouched in portrait and landscape', (tester) async {
    final demo = Profile.demo(images: false);
    final visitor = asSeenBy(demo, const ProfilePrivacy(), isFriend: false);
    final theme = resolveAppTheme(presetId: flowDarkPresetId, accentId: themeAccent.value);

    // Portrait visitor
    tester.view.devicePixelRatio = 2.0;
    tester.view.physicalSize = const Size(390 * 2, 844 * 2);
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        darkTheme: theme,
        themeMode: ThemeMode.dark,
        home: Scaffold(
          body: ProfileView(
            profile: visitor,
            own: false,
            onShare: () {},
            onFriendAction: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('profile_more_btn')), findsNothing);
    expect(find.byIcon(Icons.settings_rounded), findsNothing);
    expect(find.text('В друзья'), findsOneWidget);
    expect(find.text('Поделиться'), findsOneWidget);

    // Landscape visitor
    tester.view.physicalSize = const Size(800 * 2, 360 * 2);
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('profile_more_btn')), findsNothing);
    expect(find.byIcon(Icons.settings_rounded), findsNothing);
    expect(find.byIcon(Icons.share_rounded), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
