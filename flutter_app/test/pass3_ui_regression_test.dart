import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart' show LoopMode, ProcessingState;
import 'package:poly_music/api.dart' show Account, Api;
import 'package:poly_music/app_gradient.dart' show AppGradient, appGradient;
import 'package:poly_music/audio.dart' show PolyAudioHandler, PolyPlayerView;
import 'package:poly_music/avatar.dart' show AccountAvatar;
import 'package:poly_music/desktop/desktop_home_view.dart' show DesktopHomeView;
import 'package:poly_music/desktop/desktop_library_view.dart'
    show renameDesktopPlaylistSafely;
import 'package:poly_music/desktop/desktop_player_bar.dart' show DesktopPlayerBar;
import 'package:poly_music/desktop/desktop_search_and_detail_views.dart'
    show DesktopArtistView;
import 'package:poly_music/desktop/desktop_settings_view.dart'
    show DesktopSettingsView, normalizeDesktopStreamKbps;
import 'package:poly_music/desktop/desktop_theme_tokens.dart'
    show DesktopNavController, DesktopTokens;
import 'package:poly_music/i18n.dart' show appLang;
import 'package:poly_music/library_page.dart'
    show LibraryPage, addManyToPlaylistSheet;
import 'package:poly_music/main.dart' as app_main;
import 'package:poly_music/poly_settings_controls.dart'
    show PolySettingsDropdown;
import 'package:poly_music/search_source_preset.dart'
    show debugLocalArtistOverride;
import 'package:poly_music/src/rust/api/core.dart' show Artist, Track;
import 'package:poly_music/src/rust/api/library.dart'
    show FollowedArtist, PlaylistInfo;
import 'package:poly_music/src/rust/frb_generated.dart';
import 'package:poly_music/theme.dart'
    show
        defaultThemePresetId,
        flowDarkPresetId,
        flowLightPresetId,
        isLavaGlassPreset,
        presetById,
        resolveAppTheme,
        themeAccent,
        themePreset;
import 'package:poly_music/wave_sheet.dart' show StreakFireIcon;
import 'package:poly_music/web_core.dart';

class _StubPlayer implements PolyPlayerView {
  @override
  bool get playing => false;

  @override
  Stream<bool> get playingStream => const Stream<bool>.empty();

  @override
  int? get currentIndex => null;

  @override
  Stream<int?> get currentIndexStream => const Stream<int?>.empty();

  @override
  Duration get position => Duration.zero;

  @override
  Stream<Duration> get positionStream => const Stream<Duration>.empty();

  @override
  Duration? get duration => null;

  @override
  Stream<Duration?> get durationStream => const Stream<Duration?>.empty();

  @override
  LoopMode get loopMode => LoopMode.off;

  @override
  Stream<LoopMode> get loopModeStream => const Stream<LoopMode>.empty();

  @override
  double get speed => 1.0;

  @override
  ProcessingState get processingState => ProcessingState.ready;

  @override
  Duration get bufferedPosition => Duration.zero;

  @override
  bool get hasNext => false;

  @override
  bool get hasPrevious => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _StubAudioHandler extends BaseAudioHandler
    with QueueHandler, SeekHandler
    implements PolyAudioHandler {
  final _StubPlayer _player = _StubPlayer();

  @override
  PolyPlayerView get player => _player;

  @override
  bool isWave = false;

  @override
  List<Track> tracks = const [];

  @override
  String? loopKey;

  @override
  bool loopOn(Track t) => false;

  @override
  Track? get current => null;

  @override
  DateTime? get sleepAt => null;

  @override
  int? get sleepAfterTracks => null;

  @override
  int get fadeSec => 0;

  @override
  bool get normLoudness => true;

  @override
  final ValueNotifier<bool> shuffleOn = ValueNotifier<bool>(false);

  @override
  final ValueNotifier<double> masterVolume = ValueNotifier<double>(1.0);

  @override
  final ValueNotifier<bool> muted = ValueNotifier<bool>(false);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Pass3MockCore extends WebRustCore {
  final Map<String, String> settings = {};
  final List<int> streamQualityCalls = [];
  List<PlaylistInfo> mockPlaylists = [];
  List<Track> mockFavorites = [];
  List<FollowedArtist> mockFollowed = [];
  List<(String, int)> mockTopArtists = [];
  bool simulateSyncImportStripsLocal = true;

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
  Future<void> crateApiCoreSetStreamQuality({required int maxKbps}) async {
    streamQualityCalls.add(maxKbps);
  }

  @override
  Future<List<PlaylistInfo>> crateApiLibraryPlaylists() async =>
      List<PlaylistInfo>.of(mockPlaylists);

  @override
  Future<List<Track>> crateApiLibraryFavorites() async =>
      List<Track>.of(mockFavorites);

  @override
  Future<List<FollowedArtist>> crateApiLibraryFollowed() async =>
      List<FollowedArtist>.of(mockFollowed);

  @override
  Future<List<(String, int)>> crateApiLibraryTopArtists({
    required int limit,
  }) async =>
      mockTopArtists.take(limit).toList();

  @override
  Future<void> crateApiLibraryAddTracksToPlaylist({
    required String id,
    required List<Track> tracks,
  }) async {
    mockPlaylists = [
      for (final p in mockPlaylists)
        if (p.id == id)
          PlaylistInfo(
            id: p.id,
            name: p.name,
            tracks: [...p.tracks, ...tracks],
          )
        else
          p,
    ];
  }

  @override
  Future<void> crateApiLibraryReorderPlaylistTracks({
    required String id,
    required List<Track> tracks,
  }) async {
    mockPlaylists = [
      for (final p in mockPlaylists)
        if (p.id == id)
          PlaylistInfo(id: p.id, name: p.name, tracks: List<Track>.of(tracks))
        else
          p,
    ];
  }

  @override
  Future<String> crateApiLibrarySyncExport({required String key}) async {
    if (key != 'playlists') return '';
    final lines = <String>[];
    for (final p in mockPlaylists) {
      final encoded = [
        for (final t in p.tracks)
          '${t.source}\x1f${t.id}\x1f${t.title}\x1f${t.artist}',
      ].join('\x1d');
      lines.add('${p.id}\x1e${p.name}\x1e$encoded');
    }
    return lines.join('\n');
  }

  @override
  Future<void> crateApiLibrarySyncImport({
    required String key,
    required String value,
  }) async {
    if (key != 'playlists') return;
    final byId = {for (final p in mockPlaylists) p.id: p};
    final next = <PlaylistInfo>[];
    for (final line in value.split('\n')) {
      if (line.isEmpty) continue;
      final parts = line.split('\x1e');
      if (parts.length < 2) continue;
      final id = parts[0];
      final name = parts[1];
      final prevTracks = byId[id]?.tracks ?? const <Track>[];
      final kept = simulateSyncImportStripsLocal
          ? [
              for (final t in prevTracks)
                if (t.source != 'local') t,
            ]
          : List<Track>.of(prevTracks);
      next.add(PlaylistInfo(id: id, name: name, tracks: kept));
    }
    mockPlaylists = next;
  }
}

Track _track(String source, String id, String title, [String artist = 'Artist']) {
  return Track(
    source: source,
    id: id,
    title: title,
    artist: artist,
    durationSec: 180,
    url: 'https://example.com/$source/$id',
  );
}

void main() {
  late _Pass3MockCore mockCore;

  setUpAll(() {
    mockCore = _Pass3MockCore();
    RustLib.initMock(api: mockCore);
    app_main.audio = _StubAudioHandler();
    appLang.value = 'ru';
  });

  setUp(() {
    mockCore.settings.clear();
    mockCore.streamQualityCalls.clear();
    mockCore.mockPlaylists = [];
    mockCore.mockFavorites = [];
    mockCore.mockFollowed = [];
    mockCore.mockTopArtists = [];
    mockCore.simulateSyncImportStripsLocal = true;
    themePreset.value = defaultThemePresetId;
    themeAccent.value = '#00D2FF';
    appGradient.value = const AppGradient(mode: 'off');
    debugLocalArtistOverride = null;
  });

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    debugLocalArtistOverride = null;
    themePreset.value = defaultThemePresetId;
    appGradient.value = const AppGradient(mode: 'off');
  });

  group('Pass-3 UI Regression Suite (#649)', () {
    test('C2: renameDesktopPlaylistSafely preserves local tracks across all playlists', () async {
      final localA = _track('local', 'C:\\Music\\track_a.mp3', 'Local A');
      final remoteA = _track('youtube', 'yt_1', 'Remote A');
      final localB = _track('local', 'C:\\Music\\track_b.flac', 'Local B');

      mockCore.mockPlaylists = [
        PlaylistInfo(id: 'pl_1', name: 'Old Mix', tracks: [localA, remoteA]),
        PlaylistInfo(id: 'pl_2', name: 'Other', tracks: [localB]),
      ];

      final ok = await renameDesktopPlaylistSafely('pl_1', 'Renamed Mix');
      expect(ok, isTrue);

      final pl1 = mockCore.mockPlaylists.firstWhere((p) => p.id == 'pl_1');
      final pl2 = mockCore.mockPlaylists.firstWhere((p) => p.id == 'pl_2');
      expect(pl1.name, 'Renamed Mix');
      expect(pl1.tracks.map((t) => '${t.source}:${t.id}').toList(), [
        'local:C:\\Music\\track_a.mp3',
        'youtube:yt_1',
      ]);
      expect(pl2.tracks.map((t) => '${t.source}:${t.id}').toList(), [
        'local:C:\\Music\\track_b.flac',
      ]);
    });

    test('H21: normalizeDesktopStreamKbps maps legacy 128 -> 160 and aligns to 0/160/64', () {
      expect(normalizeDesktopStreamKbps('128'), '160');
      expect(normalizeDesktopStreamKbps('160'), '160');
      expect(normalizeDesktopStreamKbps('64'), '64');
      expect(normalizeDesktopStreamKbps('0'), '0');
      expect(normalizeDesktopStreamKbps(null), '0');
      expect(normalizeDesktopStreamKbps('999'), '0');
    });

    testWidgets('H21: DesktopSettingsView quality dropdown offers 0/160/64 and never 128', (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final nav = DesktopNavController()..settingsTab = 1;
      addTearDown(nav.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: resolveAppTheme(
            presetId: flowDarkPresetId,
            accentId: themeAccent.value,
          ),
          home: Scaffold(body: DesktopSettingsView(nav: nav)),
        ),
      );
      await tester.pumpAndSettle();

      final dropdownFinder = find.byWidgetPredicate(
        (w) =>
            w is PolySettingsDropdown<String> &&
            w.options.any((o) => o.value == '160'),
      );
      expect(dropdownFinder, findsOneWidget);
      final dropdown =
          tester.widget<PolySettingsDropdown<String>>(dropdownFinder);
      expect(
        dropdown.options.map((o) => o.value).toList(),
        equals(const ['0', '160', '64']),
      );

      dropdown.onChanged('128');
      await tester.pumpAndSettle();
      expect(mockCore.settings['stream_kbps'], '160');
      expect(mockCore.streamQualityCalls, contains(160));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('L4: AccountAvatar handles empty/whitespace displayName without StateError', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Row(
              children: [
                AccountAvatar(account: Account({'id': 1, 'display_name': ''})),
                AccountAvatar(account: Account({'id': 2, 'display_name': '   '})),
                const AccountAvatar(account: null),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.text('?'), findsNWidgets(3));
    });

    testWidgets('H28: Flow 1.5.59+ guards (barSurface #000000/#F4F3EE, no Lava mis-detect, no flame on Flow Home, no dual timers)', (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      // 1. Flow presets have special == true, but isLavaGlassPreset MUST be false.
      expect(presetById(flowDarkPresetId)?.special, isTrue);
      expect(isLavaGlassPreset(flowDarkPresetId), isFalse);
      expect(isLavaGlassPreset(flowLightPresetId), isFalse);

      // 2. DesktopTokens.barSurface uses pure #000000 on Flow Matrix and #F4F3EE on Flow Paper.
      Color? darkBar;
      themePreset.value = flowDarkPresetId;
      await tester.pumpWidget(
        MaterialApp(
          theme: resolveAppTheme(presetId: flowDarkPresetId, accentId: '#FFFFFF'),
          home: Builder(
            builder: (ctx) {
              darkBar = DesktopTokens.barSurface(ctx);
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(darkBar, const Color(0xFF000000));

      Color? lightBar;
      themePreset.value = flowLightPresetId;
      await tester.pumpWidget(
        MaterialApp(
          key: const ValueKey('flow_paper_bar_app'),
          theme: resolveAppTheme(presetId: flowLightPresetId, accentId: '#141416'),
          home: Builder(
            builder: (ctx) {
              lightBar = DesktopTokens.barSurface(ctx);
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(lightBar, const Color(0xFFF4F3EE));

      // 3. DesktopPlayerBar on Flow Matrix has no permanent dual timers under the bar.
      themePreset.value = flowDarkPresetId;
      final nav = DesktopNavController();
      addTearDown(nav.dispose);
      await tester.pumpWidget(
        MaterialApp(
          key: const ValueKey('flow_matrix_player_bar_app'),
          theme: resolveAppTheme(presetId: flowDarkPresetId, accentId: '#FFFFFF'),
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: DesktopPlayerBar(nav: nav),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('0:00'), findsNothing);

      // 4. DesktopHomeView on Flow Matrix omits flame StreakFireIcon next to «Моя волна».
      await tester.pumpWidget(
        MaterialApp(
          key: const ValueKey('flow_matrix_home_app'),
          theme: resolveAppTheme(presetId: flowDarkPresetId, accentId: '#FFFFFF'),
          home: Scaffold(body: DesktopHomeView(nav: nav)),
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.byType(StreakFireIcon), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 300));
    });

    testWidgets('H18: addManyToPlaylistSheet returns true on add and safely disposes controller after exit animation', (tester) async {
      mockCore.mockPlaylists = [
        PlaylistInfo(id: 'pl_test', name: 'Night Drive', tracks: const []),
      ];
      final toAdd = [_track('youtube', 'vid_42', 'Midnight', 'Synth')];
      bool? sheetResult;

      await tester.pumpWidget(
        MaterialApp(
          theme: resolveAppTheme(presetId: flowDarkPresetId, accentId: '#FFFFFF'),
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () async {
                  sheetResult = await addManyToPlaylistSheet(ctx, toAdd);
                },
                child: const Text('OPEN_SHEET'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('OPEN_SHEET'));
      await tester.pumpAndSettle();

      expect(find.text('Night Drive'), findsOneWidget);
      await tester.tap(find.text('Night Drive'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(sheetResult, isTrue);
      expect(mockCore.mockPlaylists.single.tracks.length, 1);
      expect(mockCore.mockPlaylists.single.tracks.single.id, 'vid_42');
    });

    testWidgets('H25: Flow Library «Подписки» tab displays followed() artists instead of topArtists()', (tester) async {
      mockCore.mockFollowed = const [
        FollowedArtist(source: 'spotify', name: 'Followed Only Artist'),
      ];
      mockCore.mockTopArtists = const [
        ('History Top Artist', 99),
      ];
      themePreset.value = flowDarkPresetId;

      await tester.pumpWidget(
        MaterialApp(
          theme: resolveAppTheme(presetId: flowDarkPresetId, accentId: '#FFFFFF'),
          home: const Scaffold(body: LibraryPage()),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Подписки'));
      await tester.pumpAndSettle();

      expect(find.text('Followed Only Artist'), findsOneWidget);
      expect(find.text('History Top Artist'), findsNothing);
    });

    testWidgets('H15: DesktopArtistView resets state on artist switch and drops stale prior-source responses', (tester) async {
      tester.view.physicalSize = const Size(1200, 860);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final slowArtistA = Completer<Artist>();
      final fastArtistB = Completer<Artist>();
      debugLocalArtistOverride = ({
        required String source,
        required String name,
        String? seedId,
      }) {
        if (name == 'Artist A') return slowArtistA.future;
        return fastArtistB.future;
      };

      final nav = DesktopNavController();
      addTearDown(nav.dispose);

      await tester.pumpWidget(
        MaterialApp(
          theme: resolveAppTheme(presetId: flowDarkPresetId, accentId: '#FFFFFF'),
          home: Scaffold(
            body: DesktopArtistView(
              nav: nav,
              artistName: 'Artist A',
              source: 'spotify',
            ),
          ),
        ),
      );
      await tester.pump();

      // Switch to Artist B while Artist A fetch is still in flight.
      await tester.pumpWidget(
        MaterialApp(
          theme: resolveAppTheme(presetId: flowDarkPresetId, accentId: '#FFFFFF'),
          home: Scaffold(
            body: DesktopArtistView(
              nav: nav,
              artistName: 'Artist B',
              source: 'spotify',
            ),
          ),
        ),
      );
      await tester.pump();

      fastArtistB.complete(
        Artist(
          name: 'Artist B',
          tracks: [_track('spotify', 'sp_b1', 'Track From B', 'Artist B')],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Track From B'), findsOneWidget);

      // Late Artist A response MUST be ignored by _artistReqSeq guard.
      slowArtistA.complete(
        Artist(
          name: 'Artist A',
          tracks: [_track('spotify', 'sp_a1', 'Stale Track From A', 'Artist A')],
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Track From B'), findsOneWidget);
      expect(find.text('Stale Track From A'), findsNothing);
      expect(Api.instance.sessionGeneration, isA<int>());

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 300));
    });
  });
}
