import 'dart:async';
import 'dart:convert' show jsonDecode, jsonEncode;
import 'dart:math' as math;
import 'dart:ui' show FontFeature, lerpDouble;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';
import '../poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/services.dart';

import '../ambient_pulse.dart';
import '../artist_page.dart' show DesktopTrackMenuAnchor;
import '../anim_settings.dart'
    show AnimPausePolicy, animPausePolicy, isAnimationsOff;
import '../api.dart';
import '../app_gradient.dart' show AppGradient, appGradient;
import '../art.dart';
import '../audio.dart' show PolyAudioHandler;
import '../avatar.dart';
import '../confirm_dialog.dart';
import '../downloads_page.dart' show downloadsTileId;
import '../flow_surface.dart'
    show FlowPlasmaTarget, FlowSurfaceCanvas, FlowSurfaceMode;
import '../history.dart' show historyVersion, listenHistory;
import '../i18n.dart';
import '../lava_glass.dart';
import '../library_page.dart' show playlistsVersion;
import '../main.dart' show audio;
import '../maintenance.dart' show MaintenanceBanner, MaintenanceController;
import '../notifications.dart' show initNotifications, unreadNotifications;
import '../offline_manager.dart' show OfflineManager;
import '../player_extras.dart' show favoritesVersion;
import '../profile_model.dart' show ProfileUser;
import '../profile_page.dart' show profileVersion;
import '../profile_view.dart' show relTime;
import '../search_source_preset.dart'
    show
        activeSearchSource,
        ensureSearchSourcePrefsLoaded,
        resolveQuickSearchSources;
import '../settings_page.dart' show tick;
import '../silk_wave.dart'
    show DesktopCrossPaneSilkWaveOverlay, DesktopWaveBridge;
import '../shared_playlist_page.dart' show sharePlaylist;
import '../smart_wave.dart' show toggleTrackFavoriteWithWave;
import '../snow_overlay.dart';
import '../social.dart' show loadFriends;
import '../src/rust/api/core.dart';
import '../src/rust/api/library.dart';
import '../sync.dart' show scheduleSync, syncVersion;
import '../poly_minimal_icons.dart' show PolyIconKind, PolyMinimalIcon;
import '../theme.dart' show isFlowSurfacePreset, isLavaGlassPreset, polyFontFallback, themePreset;
import '../tile_order.dart' show TileOrder;
import '../together.dart' show Together, TogetherLobbyHero, joinRoom;
import '../wave_collection_page.dart' show DesktopWaveCollectionView;
import '../wave_collections.dart' show WaveCollection;
import 'desktop_account_view.dart';
import 'desktop_dialogs.dart'
    show desktopSolidDialogTheme, showDesktopWaveDialog;
import 'desktop_fullscreen_player.dart';
import 'desktop_history_view.dart';
import 'desktop_home_view.dart';
import 'desktop_hotkeys.dart';
import 'desktop_library_view.dart';
import 'desktop_mini_player.dart';
import 'desktop_motion.dart';
import 'desktop_notifications_view.dart';
import 'desktop_player_bar.dart';
import 'desktop_progress_bar.dart' show DesktopPlayerBarBus;
import 'desktop_profile_view.dart';
import 'desktop_search_and_detail_views.dart';
import 'desktop_settings_view.dart';
import 'desktop_side_panel.dart';
import 'desktop_theme_tokens.dart';
import 'desktop_week_view.dart';
import 'desktop_window_chrome.dart';
import 'win_platform_service.dart'
    show WinDeepLink, WinDeepLinkKind, WinPlatformService;

/// Opens the desktop «Слушать вместе» lobby modal matching `/desktop`'s dialog.
Future<void> showDesktopTogetherDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => Theme(
      data: desktopSolidDialogTheme(ctx),
      child: ValueListenableBuilder<Map<String, dynamic>?>(
        valueListenable: Together.instance.room,
        builder: (ctx, room, _) {
          final inRoom = room != null;
          final dark = Theme.of(ctx).brightness == Brightness.dark;
          final bg = dark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
          final borderCol = dark
              ? Colors.white.withValues(alpha: 0.10)
              : Colors.black.withValues(alpha: 0.10);
          final content = ConstrainedBox(
            constraints: inRoom
                ? const BoxConstraints(maxWidth: 680, maxHeight: 620)
                : const BoxConstraints(maxWidth: 480),
            child: const _DesktopTogetherView(inDialog: true),
          );
          return Dialog(
            backgroundColor: bg,
            surfaceTintColor: Colors.transparent,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(18),
              side: BorderSide(color: borderCol, width: 1),
            ),
            clipBehavior: Clip.antiAlias,
            child: content,
          );
        },
      ),
    ),
  );
}

/// Core 3-column + bottom-dock desktop shell mirroring `/desktop` for Windows.
class DesktopShell extends StatefulWidget {
  const DesktopShell({super.key});

  @override
  State<DesktopShell> createState() => _DesktopShellState();
}

class _DesktopShellState extends State<DesktopShell> {
  final DesktopNavController _nav = DesktopNavController();
  final FocusNode _shellFocus = FocusNode(debugLabel: 'DesktopShellFocus');
  final FocusNode _searchFocus = FocusNode(debugLabel: 'DesktopSearchFocus');
  final TextEditingController _searchCtrl = TextEditingController();
  final Object _searchTapGroup = Object();
  final ValueNotifier<double> _scrollProgress = ValueNotifier<double>(0.0);
  DesktopNavTab? _lastScrollTab;

  static final RegExp _quickNonWordRe = RegExp(
    r'[^\p{L}\p{N}]+',
    unicode: true,
  );

  static const String _favoritesEntryId = '__favorites__';
  static const String _playlistOrderSettingKey = 'desktop_playlist_order_v1';
  static const String _pinnedPlaylistsSettingKey =
      'desktop_pinned_playlists_v1';

  final Map<DesktopNavTab, GlobalKey> _navKeys = {
    for (final t in DesktopNavTab.values) t: GlobalKey(),
  };
  final GlobalKey _panesStackKey = GlobalKey();
  final Map<String, GlobalKey> _playlistKeys = <String, GlobalKey>{};
  bool _narrowExpanded = false;
  int _favoritesCount = 0;
  List<String> _playlistOrder = const [];
  Set<String> _pinnedPlaylistIds = const {};
  int _playlistPrefsGen = 0;
  bool _playlistsHeaderHovered = false;
  bool _playlistsMenuOpen = false;
  bool _playlistsEditing = false;
  bool _playlistsExpanded = false;

  static const double _minMainPaneWidth = 460.0;

  static ({
    double navWidth,
    double sideWidth,
    double maxNavWidth,
    double maxSideWidth,
  }) _computePaneLayout({
    required double logicalWidth,
    required bool compactNav,
    required bool navOpen,
    required bool sideOpen,
    required double desiredNavWidth,
    required double desiredSideWidth,
  }) {
    final avail = math.max(0.0, logicalWidth - DesktopTokens.shellPadding * 2);
    final navGap = navOpen ? DesktopTokens.shellGap : 0.0;
    final sideGap = sideOpen ? DesktopTokens.shellGap : 0.0;
    final budget = math.max(0.0, avail - _minMainPaneWidth - navGap - sideGap);

    var navW = compactNav
        ? DesktopTokens.navCompactWidth
        : desiredNavWidth
            .clamp(DesktopTokens.navMinWidth, DesktopTokens.navMaxWidth)
            .toDouble();
    var sideW = desiredSideWidth
        .clamp(DesktopTokens.sideMinWidth, DesktopTokens.sideMaxWidth)
        .toDouble();

    if (navOpen && sideOpen) {
      var excess = (navW + sideW) - budget;
      if (excess > 0) {
        final sideReducible = math.max(0.0, sideW - DesktopTokens.sideMinWidth);
        final sideCut = math.min(excess, sideReducible);
        sideW -= sideCut;
        excess -= sideCut;
      }
      if (excess > 0 && !compactNav) {
        final navReducible = math.max(0.0, navW - DesktopTokens.navMinWidth);
        final navCut = math.min(excess, navReducible);
        navW -= navCut;
      }
      final maxNavW = compactNav
          ? DesktopTokens.navCompactWidth
          : (budget - sideW)
              .clamp(DesktopTokens.navMinWidth, DesktopTokens.navMaxWidth)
              .toDouble();
      final maxSideW = (budget - navW)
          .clamp(DesktopTokens.sideMinWidth, DesktopTokens.sideMaxWidth)
          .toDouble();
      return (
        navWidth: navW,
        sideWidth: sideW,
        maxNavWidth: maxNavW,
        maxSideWidth: maxSideW,
      );
    }

    if (navOpen) {
      final maxNavW = compactNav
          ? DesktopTokens.navCompactWidth
          : budget
              .clamp(DesktopTokens.navMinWidth, DesktopTokens.navMaxWidth)
              .toDouble();
      if (!compactNav) {
        navW = navW.clamp(DesktopTokens.navMinWidth, maxNavW).toDouble();
      }
      return (
        navWidth: navW,
        sideWidth: sideW,
        maxNavWidth: maxNavW,
        maxSideWidth: DesktopTokens.sideMaxWidth,
      );
    }

    if (sideOpen) {
      final maxSideW = budget
          .clamp(DesktopTokens.sideMinWidth, DesktopTokens.sideMaxWidth)
          .toDouble();
      sideW = sideW.clamp(DesktopTokens.sideMinWidth, maxSideW).toDouble();
      return (
        navWidth: navW,
        sideWidth: sideW,
        maxNavWidth: DesktopTokens.navMaxWidth,
        maxSideWidth: maxSideW,
      );
    }

    return (
      navWidth: navW,
      sideWidth: sideW,
      maxNavWidth: DesktopTokens.navMaxWidth,
      maxSideWidth: DesktopTokens.sideMaxWidth,
    );
  }

  List<PlaylistInfo> _playlists = const [];
  Set<String> _likedTrackKeys = const {};
  final ValueNotifier<_SearchOverlayData> _searchOverlay =
      ValueNotifier<_SearchOverlayData>(const _SearchOverlayData());
  final ValueNotifier<String?> _ambientArt = ValueNotifier<String?>(null);
  late final Listenable _searchBoxListenable = Listenable.merge([
    _searchFocus,
    _searchCtrl,
  ]);
  late final Listenable _suggestionsOverlayListenable = Listenable.merge([
    _searchOverlay,
    _nav,
  ]);
  bool _sideInitDone = false;
  VoidCallback? _togetherClosedCb;

  void _onPendingDeepLinkChanged() {
    _drainPendingDeepLink();
  }

  void _drainPendingDeepLink() {
    final link = WinPlatformService.instance.pendingDeepLink.value;
    if (link == null ||
        !Api.instance.signedIn ||
        Api.instance.account.value == null) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !Api.instance.signedIn ||
          Api.instance.account.value == null) {
        return;
      }
      final cur = WinPlatformService.instance.pendingDeepLink.value;
      if (!identical(cur, link)) return;
      WinPlatformService.instance.pendingDeepLink.value = null;
      unawaited(_handleDesktopDeepLink(link));
    });
  }
  bool _draggingNav = false;
  bool _draggingSide = false;
  double _dragNavWidth = DesktopTokens.navWidth;
  double _dragSideWidth = DesktopTokens.sideWidth;
  Timer? _suggestDebounce;
  Timer? _quickTrackDebounce;
  List<Track>? _cachedFavorites;
  List<Track>? _cachedHistory;
  Future<void>? _localPoolFuture;
  int _suggestGen = 0;
  int _searchSubmitSeq = 0;
  bool _syncingSearchText = false;
  StreamSubscription<MediaItem?>? _mediaSub;
  StreamSubscription<bool>? _playingSub;

  bool get _isWidgetTest =>
      WidgetsBinding.instance.runtimeType.toString().contains('Test');

  PolyAudioHandler? get _safeAudio {
    try {
      return audio;
    } catch (_) {
      return null;
    }
  }

  late final Listenable _ambientPauseListenable = Listenable.merge([
    WinPlatformService.instance.hiddenToTray,
    WinPlatformService.instance.windowMinimized,
    WinPlatformService.instance.windowFocused,
    animPausePolicy,
  ]);

  void _syncDesktopAmbientPause() {
    AmbientPulse.instance.setPaused(
      !WinPlatformService.instance.shouldRunAmbientMotion,
    );
  }

  @override
  void initState() {
    super.initState();
    DesktopWaveBridge.shellPanesKey = _panesStackKey;
    _ambientPauseListenable.addListener(_syncDesktopAmbientPause);
    _syncDesktopAmbientPause();
    unawaited(initDesktopUiZoom());
    unawaited(_nav.loadPersistedState());
    unawaited(ensureSearchSourcePrefsLoaded());
    unawaited(DesktopLocalHotkeys.instance.ensureLoaded());
    WinPlatformService.instance.onMediaActionHook = _handleNativeMediaAction;
    WinPlatformService.instance.onDeepLink = _handleDesktopDeepLink;
    WinPlatformService.instance.pendingDeepLink.addListener(
      _onPendingDeepLinkChanged,
    );
    _drainPendingDeepLink();
    _nav.addListener(_onNavChanged);
    _searchFocus.addListener(_onSearchFocusChanged);
    HardwareKeyboard.instance.addHandler(_handleHardwareKey);
    playlistsVersion.addListener(_loadPlaylists);
    syncVersion.addListener(_loadPlaylists);
    favoritesVersion.addListener(_invalidateLocalTrackCache);
    historyVersion.addListener(_invalidateLocalTrackCache);
    syncVersion.addListener(_invalidateLocalTrackCache);
    unawaited(_loadPlaylistSidebarPrefs());
    unawaited(_loadPlaylists());

    final a = _safeAudio;
    if (a != null) {
      _ambientArt.value = _resolveCurrentArt(a);
      WinPlatformService.instance.syncMediaState(
        item: a.mediaItem.valueOrNull,
        playing: a.player.playing,
      );
      _mediaSub = a.mediaItem.listen((item) {
        if (!mounted) return;
        final nextArt = _resolveCurrentArt(a);
        if (nextArt != _ambientArt.value) {
          _ambientArt.value = nextArt;
        }
        WinPlatformService.instance.syncMediaState(
          item: item,
          playing: a.player.playing,
        );
      });
      _playingSub = a.player.playingStream.distinct().listen((playing) {
        if (!mounted) return;
        WinPlatformService.instance.syncMediaState(
          item: a.mediaItem.valueOrNull,
          playing: playing,
        );
      });
    }

    if (!_isWidgetTest) {
      MaintenanceController.instance.startMonitoring();
      _togetherClosedCb = () {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(tr('Комната закрыта'))),
          );
        }
      };
      Together.instance.onClosed = _togetherClosedCb;
      initNotifications(onOpen: _handleNotificationPayload).catchError((_) {});
    }
  }

  Future<void> _handleDesktopDeepLink(WinDeepLink link) async {
    if (!mounted) return;
    if (!Api.instance.signedIn || Api.instance.account.value == null) {
      WinPlatformService.instance.pendingDeepLink.value = link;
      return;
    }
    unawaited(WinPlatformService.instance.showMainWindow());
    switch (link.kind) {
      case WinDeepLinkKind.playlist:
        final code = link.code;
        if (code != null && code.isNotEmpty) {
          _nav.openSharedPlaylistView(code);
        }
      case WinDeepLinkKind.profile:
        final username = link.username;
        if (username != null && username.isNotEmpty) {
          _nav.openUserProfileView(username);
        }
      case WinDeepLinkKind.shortTrack:
      case WinDeepLinkKind.track:
        await WinPlatformService.instance.dispatchDeepLink(link);
    }
  }

  void _handleNotificationPayload(String payload) {
    if (!mounted) return;
    if (payload == 'update') {
      _hideSuggestions();
      if (_nav.tab != DesktopNavTab.settings || _nav.activePlaylistId != null) {
        _syncSearchText('');
        _nav.setSearchQuery('');
      }
      unawaited(WinPlatformService.instance.showMainWindow());
      _nav.openSettingsUpdates();
    } else if (payload.startsWith('u:')) {
      final handle = payload.substring(2).trim();
      if (handle.isNotEmpty) {
        _nav.openUserProfileView(handle);
      }
    } else if (payload.startsWith('r:')) {
      final code = payload.substring(2).trim();
      if (code.isNotEmpty) {
        unawaited(
          joinRoom(context, code).then((_) {
            if (mounted && Together.instance.room.value != null) {
              _selectTab(DesktopNavTab.together);
            }
          }).catchError((_) {}),
        );
      }
    } else if (payload.startsWith('p:')) {
      final code = payload.substring(2).trim();
      if (code.isNotEmpty) {
        _nav.openSharedPlaylistView(code);
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_sideInitDone) {
      _sideInitDone = true;
      if (_nav.rightSideEnabled &&
          MediaQuery.sizeOf(context).width >= 1240 &&
          _nav.sideMode == DesktopSideMode.none) {
        _nav.setSideMode(DesktopSideMode.queue);
      }
    }
  }

  @override
  void dispose() {
    if (DesktopWaveBridge.shellPanesKey == _panesStackKey) {
      DesktopWaveBridge.shellPanesKey = null;
      DesktopWaveBridge.clear();
    }
    _ambientPauseListenable.removeListener(_syncDesktopAmbientPause);
    HardwareKeyboard.instance.removeHandler(_handleHardwareKey);
    _suggestDebounce?.cancel();
    _quickTrackDebounce?.cancel();
    _mediaSub?.cancel();
    _playingSub?.cancel();
    if (WinPlatformService.instance.onMediaActionHook ==
        _handleNativeMediaAction) {
      WinPlatformService.instance.onMediaActionHook = null;
    }
    WinPlatformService.instance.pendingDeepLink.removeListener(
      _onPendingDeepLinkChanged,
    );
    if (WinPlatformService.instance.onDeepLink == _handleDesktopDeepLink) {
      WinPlatformService.instance.onDeepLink = null;
    }
    if (_togetherClosedCb != null &&
        identical(Together.instance.onClosed, _togetherClosedCb)) {
      Together.instance.onClosed = null;
    }
    playlistsVersion.removeListener(_loadPlaylists);
    syncVersion.removeListener(_loadPlaylists);
    favoritesVersion.removeListener(_invalidateLocalTrackCache);
    historyVersion.removeListener(_invalidateLocalTrackCache);
    syncVersion.removeListener(_invalidateLocalTrackCache);
    _nav.removeListener(_onNavChanged);
    _scrollProgress.dispose();
    _searchFocus.removeListener(_onSearchFocusChanged);
    _searchOverlay.dispose();
    _ambientArt.dispose();
    _searchCtrl.dispose();
    _searchFocus.dispose();
    _shellFocus.dispose();
    _nav.dispose();
    super.dispose();
  }

  String? _resolveCurrentArt(PolyAudioHandler a) {
    try {
      return a.mediaItem.valueOrNull?.artUri?.toString() ?? a.current?.artwork;
    } catch (_) {
      return null;
    }
  }

  Future<void> _loadPlaylistSidebarPrefs() async {
    final startGen = _playlistPrefsGen;
    List<String> loadedOrder = const [];
    Set<String> loadedPinned = const {};
    try {
      final rawOrder = await getSetting(key: _playlistOrderSettingKey);
      if (rawOrder != null && rawOrder.trim().isNotEmpty) {
        final decoded = jsonDecode(rawOrder);
        if (decoded is List) {
          loadedOrder = [
            for (final item in decoded)
              if (item is String && item.isNotEmpty) item,
          ];
        }
      }
    } catch (_) {}
    try {
      final rawPinned = await getSetting(key: _pinnedPlaylistsSettingKey);
      if (rawPinned != null && rawPinned.trim().isNotEmpty) {
        final decoded = jsonDecode(rawPinned);
        if (decoded is List) {
          loadedPinned = {
            for (final item in decoded)
              if (item is String && item.isNotEmpty) item,
          };
        }
      }
    } catch (_) {}
    if (!mounted || _playlistPrefsGen != startGen) return;
    setState(() {
      _playlistOrder = loadedOrder;
      _pinnedPlaylistIds = loadedPinned;
    });
  }

  Future<void> _refreshFavoritesCount() async {
    try {
      final favs = await favorites();
      if (!mounted) return;
      if (favs.length != _favoritesCount) {
        setState(() => _favoritesCount = favs.length);
      }
    } catch (_) {}
  }

  Future<void> _loadPlaylists() async {
    try {
      await TileOrder.instance.load().catchError((_) {});
      final results = await Future.wait<Object>([
        playlists().catchError((_) => <PlaylistInfo>[]),
        favorites().catchError((_) => <Track>[]),
      ]);
      final raw = results[0] as List<PlaylistInfo>;
      final favs = results[1] as List<Track>;
      final orderMap = <String, int>{
        for (var i = 0; i < TileOrder.instance.order.length; i++)
          TileOrder.instance.order[i]: i,
      };
      final list = List<PlaylistInfo>.of(raw)
        ..sort(
          (a, b) => (orderMap[a.id] ?? 9999).compareTo(orderMap[b.id] ?? 9999),
        );
      if (!mounted) return;
      setState(() {
        _playlists = list;
        _favoritesCount = favs.length;
        final validIds = {for (final p in list) p.id};
        _playlistKeys.removeWhere((k, _) => !validIds.contains(k));
        for (final p in list) {
          _playlistKeys.putIfAbsent(p.id, GlobalKey.new);
        }
      });
    } catch (_) {}
  }

  List<_SidebarPlaylistEntry> _orderedPlaylistEntries() {
    final entries = <_SidebarPlaylistEntry>[
      _SidebarPlaylistEntry.favorites(trackCount: _favoritesCount),
      for (final p in _playlists) _SidebarPlaylistEntry.playlist(p),
    ];
    final defaultIdx = <String, int>{
      for (var i = 0; i < entries.length; i++) entries[i].id: i,
    };
    final orderMap = <String, int>{
      for (var i = 0; i < _playlistOrder.length; i++) _playlistOrder[i]: i,
    };
    int rankOf(_SidebarPlaylistEntry e) {
      final explicit = orderMap[e.id];
      if (explicit != null) return explicit;
      if (e.isFavorites && _playlistOrder.isEmpty) return -1;
      return 10000 + (defaultIdx[e.id] ?? 0);
    }

    entries.sort((a, b) {
      final aPinned = _pinnedPlaylistIds.contains(a.id);
      final bPinned = _pinnedPlaylistIds.contains(b.id);
      if (aPinned != bPinned) return aPinned ? -1 : 1;
      final r = rankOf(a).compareTo(rankOf(b));
      if (r != 0) return r;
      return (defaultIdx[a.id] ?? 0).compareTo(defaultIdx[b.id] ?? 0);
    });
    return entries;
  }

  void _togglePinPlaylistEntry(String id) {
    tick();
    _playlistPrefsGen++;
    final nextPinned = Set<String>.of(_pinnedPlaylistIds);
    if (!nextPinned.add(id)) {
      nextPinned.remove(id);
    }
    setState(() {
      _pinnedPlaylistIds = nextPinned;
    });
    unawaited(
      setSetting(
        key: _pinnedPlaylistsSettingKey,
        value: jsonEncode(nextPinned.toList()),
      ).catchError((_) {}),
    );
  }

  void _reorderPlaylistEntries(int oldIndex, int newIndex) {
    final entries = _orderedPlaylistEntries();
    if (oldIndex < 0 || oldIndex >= entries.length) return;
    var target = newIndex;
    final pinnedCount =
        entries.where((e) => _pinnedPlaylistIds.contains(e.id)).length;
    final movingPinned = _pinnedPlaylistIds.contains(entries[oldIndex].id);
    if (movingPinned) {
      target = target.clamp(0, math.max(0, pinnedCount - 1));
    } else {
      target = target.clamp(
        math.min(pinnedCount, entries.length - 1),
        entries.length - 1,
      );
    }
    if (target == oldIndex) return;
    tick();
    _playlistPrefsGen++;
    final moved = entries.removeAt(oldIndex);
    entries.insert(target, moved);
    final nextOrder = [for (final e in entries) e.id];
    setState(() {
      _playlistOrder = nextOrder;
    });
    unawaited(
      setSetting(
        key: _playlistOrderSettingKey,
        value: jsonEncode(nextOrder),
      ).catchError((_) {}),
    );
  }

  void _onNavChanged() {
    if (!mounted) return;
    if (_lastScrollTab != _nav.tab) {
      _lastScrollTab = _nav.tab;
      if (_scrollProgress.value != 0.0) {
        _scrollProgress.value = 0.0;
      }
    }
    if (_nav.tab == DesktopNavTab.player) {
      final ov = _searchOverlay.value;
      if (ov.show || ov.suggestions.isNotEmpty || ov.quickTracks.isNotEmpty) {
        _hideSuggestions();
      }
      if (_searchFocus.hasFocus) {
        _searchFocus.unfocus();
      }
    }
    if (_nav.searchQuery != _searchCtrl.text && !_syncingSearchText) {
      _syncingSearchText = true;
      _searchCtrl.value = TextEditingValue(
        text: _nav.searchQuery,
        selection: TextSelection.collapsed(offset: _nav.searchQuery.length),
      );
      _syncingSearchText = false;
    }
  }

  void _onSearchFocusChanged() {
    final ov = _searchOverlay.value;
    if (!_searchFocus.hasFocus && ov.show) {
      _searchOverlay.value = ov.copyWith(show: false);
    } else if (_searchFocus.hasFocus &&
        !_isLocalSearchContext &&
        (ov.suggestions.isNotEmpty || ov.quickTracks.isNotEmpty) &&
        !ov.show) {
      _searchOverlay.value = ov.copyWith(show: true);
    }
  }

  bool get _isLocalSearchContext =>
      _nav.tab == DesktopNavTab.library ||
      _nav.tab == DesktopNavTab.favorites ||
      _nav.tab == DesktopNavTab.history;

  void _invalidateLocalTrackCache() {
    _cachedFavorites = null;
    _cachedHistory = null;
    unawaited(_refreshFavoritesCount());
    final ov = _searchOverlay.value;
    if (ov.show && ov.quickTracks.isNotEmpty) {
      unawaited(_ensureLocalTrackCache().then((_) {
        if (mounted) {
          _searchOverlay.value = _searchOverlay.value.copyWith(
            likedTrackKeys: Set<String>.of(_likedTrackKeys),
          );
        }
      }));
    }
  }

  Future<void> _ensureLocalTrackCache() {
    if (_cachedFavorites != null && _cachedHistory != null) {
      return Future<void>.value();
    }
    return _localPoolFuture ??= () async {
      try {
        final results = await Future.wait<List<Track>>([
          _cachedFavorites != null
              ? Future<List<Track>>.value(_cachedFavorites!)
              : favorites().catchError((_) => <Track>[]),
          _cachedHistory != null
              ? Future<List<Track>>.value(_cachedHistory!)
              : listenHistory()
                  .then((items) => [for (final (t, _) in items) t])
                  .catchError((_) => <Track>[]),
        ]);
        _cachedFavorites = results[0];
        _cachedHistory = results[1];
        _likedTrackKeys = {
          for (final t in results[0]) '${t.source}:${t.id}',
        };
      } finally {
        _localPoolFuture = null;
      }
    }();
  }

  List<Track> _collectInMemoryLocalTracks({bool includeCurrentQuick = false}) {
    final out = <Track>[];
    final seen = <String>{};
    void addAll(Iterable<Track>? items) {
      if (items == null) return;
      for (final t in items) {
        if (seen.add('${t.source}:${t.id}')) {
          out.add(t);
        }
      }
    }

    addAll(_cachedFavorites);
    addAll(_cachedHistory);
    for (final p in _playlists) {
      addAll(p.tracks);
    }
    final curQuick = _searchOverlay.value.quickTracks;
    if (includeCurrentQuick && curQuick.isNotEmpty) {
      addAll(curQuick);
    }
    return out;
  }

  static String _normalizeQuickText(String input) {
    return input
        .toLowerCase()
        .replaceAll('ё', 'е')
        .replaceAll(_quickNonWordRe, ' ')
        .trim();
  }

  static List<String> _tokenizeQuickText(String normalized) {
    if (normalized.isEmpty) return const <String>[];
    return normalized.split(' ').where((t) => t.isNotEmpty).toList();
  }

  static int _scoreQuickTrack(String rawQuery, Track track) {
    final nq = _normalizeQuickText(rawQuery);
    if (nq.isEmpty) return 0;
    final nt = _normalizeQuickText(track.title);
    if (nt.isEmpty) return 0;
    final na = _normalizeQuickText(track.artist);
    final combined = na.isEmpty ? nt : '$na $nt';

    if (nq.length < 3) {
      if (nt == nq) return 100;
      if (nt.startsWith(nq)) return 90;
      final titleTokens = _tokenizeQuickText(nt);
      if (titleTokens.any((tt) => tt.startsWith(nq))) return 76;
      if (na.isNotEmpty) {
        if (na.startsWith(nq)) return 72;
        final artistTokens = _tokenizeQuickText(na);
        if (artistTokens.any((at) => at.startsWith(nq))) return 64;
      }
      return 0;
    }

    if (nt == nq) return 100;
    if (na.isNotEmpty && (combined == nq || '$nt $na' == nq)) return 95;
    if (nt.startsWith(nq) || (na.isNotEmpty && combined.startsWith(nq))) {
      return 80;
    }

    final qTokens = _tokenizeQuickText(nq).where((t) => t.length >= 2).toList();
    if (qTokens.isNotEmpty) {
      final combinedTokens = _tokenizeQuickText(combined);
      final titleTokens = _tokenizeQuickText(nt);
      final allMatch = qTokens.every(
        (qt) => combinedTokens.any((ct) => ct.startsWith(qt)),
      );
      if (allMatch) {
        final hasTitleToken = qTokens.any(
          (qt) => titleTokens.any((tt) => tt.startsWith(qt)),
        );
        if (hasTitleToken) return 75;
      }
    }

    if (nq.length >= 4 && nt.contains(nq)) return 65;
    return 0;
  }

  static List<Track> _rankQuickTracks(
    String rawQuery,
    Iterable<Track> pool, {
    int limit = 5,
  }) {
    final nq = _normalizeQuickText(rawQuery);
    if (nq.isEmpty) return const <Track>[];

    final scored = <({
      Track track,
      int score,
      int titleStarts,
      int hasArt,
      int hasDur,
    })>[];
    final seenIds = <String>{};
    final seenMeta = <String>{};

    for (final track in pool) {
      if (!seenIds.add('${track.source}:${track.id}')) continue;
      final score = _scoreQuickTrack(rawQuery, track);
      if (score < 60) continue;

      final metaKey =
          '${_normalizeQuickText(track.title)}|${_normalizeQuickText(track.artist)}';
      if (!seenMeta.add(metaKey)) continue;

      final titleStarts = _normalizeQuickText(track.title).startsWith(nq)
          ? 1
          : 0;
      final hasArt =
          (track.artwork != null && track.artwork!.isNotEmpty) ? 1 : 0;
      final hasDur = track.durationSec > 0 ? 1 : 0;
      scored.add((
        track: track,
        score: score,
        titleStarts: titleStarts,
        hasArt: hasArt,
        hasDur: hasDur,
      ));
    }

    scored.sort((a, b) {
      final s = b.score.compareTo(a.score);
      if (s != 0) return s;
      final ts = b.titleStarts.compareTo(a.titleStarts);
      if (ts != 0) return ts;
      final art = b.hasArt.compareTo(a.hasArt);
      if (art != 0) return art;
      return b.hasDur.compareTo(a.hasDur);
    });
    return [for (final item in scored.take(limit)) item.track];
  }

  static Future<List<Track>> _safeSearchIn(String query, String source) async {
    try {
      return await searchIn(query: query, source: source)
          .timeout(const Duration(milliseconds: 2800), onTimeout: () => <Track>[])
          .catchError((_) => <Track>[]);
    } catch (_) {
      return const <Track>[];
    }
  }

  Future<void> _loadLocalTrackCacheAndMatch(String q, int gen) async {
    await _ensureLocalTrackCache();
    if (!mounted || gen != _suggestGen) return;
    if (_searchCtrl.text.trim() != q) return;
    final ranked = _rankQuickTracks(
      q,
      _collectInMemoryLocalTracks(includeCurrentQuick: true),
      limit: 5,
    );
    if (ranked.isEmpty) return;
    final ov = _searchOverlay.value;
    _searchOverlay.value = ov.copyWith(
      quickTracks: ranked,
      likedTrackKeys: Set<String>.of(_likedTrackKeys),
      show: _searchFocus.hasFocus ? true : ov.show,
    );
  }

  Future<void> _searchQuickTrackOnline(String q, int gen) async {
    await ensureSearchSourcePrefsLoaded();
    if (!mounted || gen != _suggestGen) return;
    final quickSources = resolveQuickSearchSources(
      activeSearchSource.value,
      includeSpotify: false,
    );
    final onlineFuture = Future.wait<List<Track>>([
      for (final s in quickSources) _safeSearchIn(q, s),
    ]);
    await _ensureLocalTrackCache();
    final onlineLists = await onlineFuture;
    if (!mounted || gen != _suggestGen) return;
    if (_searchCtrl.text.trim() != q) return;

    final candidates = <Track>[
      ..._collectInMemoryLocalTracks(),
      for (final list in onlineLists) ...list,
    ];
    final ranked = _rankQuickTracks(q, candidates, limit: 5);
    final ov = _searchOverlay.value;
    final nextShow =
        (ov.suggestions.isNotEmpty || ranked.isNotEmpty) &&
        _searchFocus.hasFocus;
    _searchOverlay.value = ov.copyWith(
      quickTracks: ranked,
      likedTrackKeys: Set<String>.of(_likedTrackKeys),
      show: nextShow,
    );
  }

  Future<void> _toggleQuickTrackLike(Track track) async {
    tick();
    final key = '${track.source}:${track.id}';
    final wasLiked = _likedTrackKeys.contains(key);
    final optimistic = Set<String>.of(_likedTrackKeys);
    if (wasLiked) {
      optimistic.remove(key);
    } else {
      optimistic.add(key);
    }
    _likedTrackKeys = optimistic;
    _searchOverlay.value = _searchOverlay.value.copyWith(
      likedTrackKeys: optimistic,
    );
    try {
      final liked = await toggleTrackFavoriteWithWave(track);
      favoritesVersion.value++;
      scheduleSync();
      if (!mounted) return;
      final next = Set<String>.of(_likedTrackKeys);
      if (liked) {
        next.add(key);
      } else {
        next.remove(key);
      }
      _likedTrackKeys = next;
      _searchOverlay.value = _searchOverlay.value.copyWith(
        likedTrackKeys: next,
      );
    } catch (_) {
      if (!mounted) return;
      final next = Set<String>.of(_likedTrackKeys);
      if (wasLiked) {
        next.add(key);
      } else {
        next.remove(key);
      }
      _likedTrackKeys = next;
      _searchOverlay.value = _searchOverlay.value.copyWith(
        likedTrackKeys: next,
      );
    }
  }

  void _playQuickTrack(Track track) {
    tick();
    _hideSuggestions();
    _searchFocus.unfocus();
    final a = _safeAudio;
    if (a == null) return;
    final cur = a.current;
    if (cur != null && cur.source == track.source && cur.id == track.id) {
      if (a.player.playing) {
        unawaited(a.pause().catchError((_) {}));
      } else {
        unawaited(a.play().catchError((_) {}));
      }
      return;
    }
    unawaited(a.playList([track], 0).catchError((_) {}));
  }

  void _selectTab(DesktopNavTab next) {
    tick();
    _hideSuggestions();
    if (_nav.tab != next || _nav.activePlaylistId != null) {
      _syncSearchText('');
      _nav.setSearchQuery('');
    }
    _nav.selectTab(next);
    if (next == DesktopNavTab.search) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _nav.tab == DesktopNavTab.search) {
          _searchFocus.requestFocus();
        }
      });
    } else if (_searchFocus.hasFocus) {
      _searchFocus.unfocus();
    }
  }

  void _openPlaylist(String id) {
    tick();
    _hideSuggestions();
    if (_nav.activePlaylistId != id) {
      _syncSearchText('');
      _nav.setSearchQuery('');
    }
    _nav.openPlaylist(id);
  }

  void _syncSearchText(String text) {
    _syncingSearchText = true;
    _searchCtrl.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _syncingSearchText = false;
  }

  void _hideSuggestions() {
    _suggestDebounce?.cancel();
    _quickTrackDebounce?.cancel();
    _suggestGen++;
    final ov = _searchOverlay.value;
    if (ov.show || ov.suggestions.isNotEmpty || ov.quickTracks.isNotEmpty) {
      _searchOverlay.value = ov.copyWith(
        show: false,
        suggestions: const [],
        quickTracks: const [],
      );
    }
  }

  void _onSearchChanged(String raw) {
    if (_syncingSearchText) return;
    if (_isLocalSearchContext) {
      _hideSuggestions();
      _nav.setSearchQuery(raw);
      return;
    }
    _suggestDebounce?.cancel();
    _quickTrackDebounce?.cancel();
    final q = raw.trim();
    if (q.isEmpty) {
      _suggestGen++;
      final ov = _searchOverlay.value;
      if (ov.show || ov.suggestions.isNotEmpty || ov.quickTracks.isNotEmpty) {
        _searchOverlay.value = ov.copyWith(
          show: false,
          suggestions: const [],
          quickTracks: const [],
        );
      }
      return;
    }
    final gen = ++_suggestGen;
    final instantQuick = _rankQuickTracks(
      q,
      _collectInMemoryLocalTracks(includeCurrentQuick: true),
      limit: 5,
    );
    final curOv = _searchOverlay.value;
    final nextShow = instantQuick.isNotEmpty && _searchFocus.hasFocus
        ? true
        : (curOv.suggestions.isEmpty && instantQuick.isEmpty
            ? false
            : curOv.show);
    _searchOverlay.value = curOv.copyWith(
      quickTracks: instantQuick,
      likedTrackKeys: Set<String>.of(_likedTrackKeys),
      show: nextShow,
    );

    _suggestDebounce = Timer(const Duration(milliseconds: 180), () async {
      List<String> hints = const [];
      try {
        hints = await suggest(prefix: q);
      } catch (_) {}
      if (!mounted || gen != _suggestGen) return;
      if (_searchCtrl.text.trim() != q) return;
      final ov = _searchOverlay.value;
      final nextHints = hints.take(4).toList();
      _searchOverlay.value = ov.copyWith(
        suggestions: nextHints,
        show: (nextHints.isNotEmpty || ov.quickTracks.isNotEmpty) &&
            _searchFocus.hasFocus,
      );
    });

    if (_cachedFavorites == null || _cachedHistory == null) {
      unawaited(_loadLocalTrackCacheAndMatch(q, gen));
    }
    _quickTrackDebounce = Timer(const Duration(milliseconds: 260), () {
      unawaited(_searchQuickTrackOnline(q, gen));
    });
  }

  void _submitGlobalSearch(String raw) {
    final q = raw.trim();
    _hideSuggestions();
    if (_isLocalSearchContext) {
      _nav.setSearchQuery(raw);
      return;
    }
    _syncSearchText(q);
    _searchFocus.unfocus();
    _nav.setSearchQuery(q);
    if (_nav.tab == DesktopNavTab.search) {
      setState(() => _searchSubmitSeq++);
    } else {
      _searchSubmitSeq++;
      if (q.isNotEmpty) {
        _nav.selectTab(DesktopNavTab.search);
      }
    }
  }

  void _clearSearch() {
    _hideSuggestions();
    _syncSearchText('');
    _nav.setSearchQuery('');
    if (_nav.tab == DesktopNavTab.search) {
      setState(() {});
    }
  }

  Future<void> _showCreatePlaylistDialog() async {
    final name = await showDesktopPlaylistNameDialog(
      context,
      title: tr('Новый плейлист'),
      confirmLabel: tr('Создать'),
      maxLength: 80,
      trimResult: true,
      dialogTheme: desktopSolidDialogTheme(context),
      backgroundColor: DesktopTokens.dialogSurface(context),
      shape: DesktopTokens.dialogShape(context),
    );
    if (name == null || name.isEmpty || !mounted) return;
    try {
      final created = await createPlaylist(name: name);
      playlistsVersion.value++;
      scheduleSync();
      if (mounted) _openPlaylist(created.id);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Не получилось создать плейлист'))),
        );
      }
    }
  }

  Future<void> _playPlaylist(PlaylistInfo p) async {
    tick();
    final a = _safeAudio;
    if (p.tracks.isEmpty || a == null) {
      _openPlaylist(p.id);
      return;
    }
    try {
      await a.playList(p.tracks, 0);
    } catch (_) {}
  }

  Future<void> _renamePlaylist(PlaylistInfo p) async {
    tick();
    final nextName = await showDesktopPlaylistNameDialog(
      context,
      title: tr('Переименовать'),
      confirmLabel: tr('Сохранить'),
      initialValue: p.name,
      maxLength: 120,
      dialogTheme: desktopSolidDialogTheme(context),
      backgroundColor: DesktopTokens.dialogSurface(context),
      shape: DesktopTokens.dialogShape(context),
    );
    if (nextName == null || !mounted) return;
    final clean = nextName.replaceAll(RegExp(r'[\x1f\x1e\r\n]'), ' ').trim();
    if (clean.isEmpty || clean == p.name) return;

    try {
      final ok = await renameDesktopPlaylistSafely(p.id, clean);
      if (!ok) return;
      playlistsVersion.value++;
      profileVersion.value++;
      scheduleSync();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Сохранено'))),
        );
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Не получилось'))),
        );
      }
    }
  }

  Future<void> _deletePlaylist(PlaylistInfo p) async {
    tick();
    final ok = await showPolyConfirmDialog(
      context,
      title: tr('Удалить плейлист?'),
      message: tr('Плейлист «{name}» будет удалён без возможности восстановления.')
          .replaceAll('{name}', p.name),
      yesLabel: tr('Удалить'),
      isDanger: true,
    );
    if (!ok || !mounted) return;
    try {
      await deletePlaylist(id: p.id);
      unawaited(OfflineManager.instance.removePlaylistAutoDownloadId(p.id));
      if (!_isWidgetTest) {
        await TileOrder.instance.removeTile(p.id);
      }
      if (_pinnedPlaylistIds.contains(p.id) || _playlistOrder.contains(p.id)) {
        _playlistPrefsGen++;
        final nextPinned = Set<String>.of(_pinnedPlaylistIds)..remove(p.id);
        final nextOrder = [
          for (final id in _playlistOrder)
            if (id != p.id) id,
        ];
        if (mounted) {
          setState(() {
            _pinnedPlaylistIds = nextPinned;
            _playlistOrder = nextOrder;
          });
        }
        unawaited(
          setSetting(
            key: _pinnedPlaylistsSettingKey,
            value: jsonEncode(nextPinned.toList()),
          ).catchError((_) {}),
        );
        unawaited(
          setSetting(
            key: _playlistOrderSettingKey,
            value: jsonEncode(nextOrder),
          ).catchError((_) {}),
        );
      }
      if (_nav.tab == DesktopNavTab.library && _nav.activePlaylistId == p.id) {
        _nav.selectTab(DesktopNavTab.library);
      }
      playlistsVersion.value++;
      profileVersion.value++;
      scheduleSync();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Не получилось'))),
        );
      }
    }
  }

  bool _handleHardwareKey(KeyEvent event) {
    if (!mounted ||
        event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.escape) {
      return false;
    }
    final nav = Navigator.maybeOf(context);
    if (nav != null && nav.canPop()) {
      return false;
    }
    if (ModalRoute.of(context)?.isCurrent != true) {
      return false;
    }
    if (_searchOverlay.value.show) {
      _hideSuggestions();
      _searchFocus.unfocus();
      return true;
    }
    if (_searchFocus.hasFocus) {
      _searchFocus.unfocus();
      _shellFocus.requestFocus();
      return true;
    }
    if (_nav.fullscreenPlayer ||
        _nav.tab == DesktopNavTab.player ||
        _nav.tab == DesktopNavTab.userProfile ||
        _nav.tab == DesktopNavTab.artist ||
        _nav.tab == DesktopNavTab.sharedPlaylist ||
        _nav.tab == DesktopNavTab.album ||
        _nav.tab == DesktopNavTab.collection) {
      tick();
      _nav.goBack();
      return true;
    }
    return false;
  }

  KeyEventResult _handleGlobalKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    WinPlatformService.instance.markUserActivity();
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape &&
        event is KeyDownEvent &&
        Navigator.of(context).canPop()) {
      unawaited(Navigator.of(context).maybePop());
      return KeyEventResult.handled;
    }
    if (ModalRoute.of(context)?.isCurrent != true) {
      return KeyEventResult.ignored;
    }

    final primaryFocus = FocusManager.instance.primaryFocus;
    final inEditable = primaryFocus?.context?.widget is EditableText ||
        primaryFocus?.context?.findAncestorWidgetOfExactType<EditableText>() !=
            null;

    if (key == LogicalKeyboardKey.escape) {
      if (event is KeyRepeatEvent) return KeyEventResult.ignored;
      if (_searchOverlay.value.show) {
        _hideSuggestions();
        return KeyEventResult.handled;
      }
      if (_nav.fullscreenPlayer ||
          _nav.tab == DesktopNavTab.player ||
          _nav.tab == DesktopNavTab.userProfile ||
          _nav.tab == DesktopNavTab.artist ||
          _nav.tab == DesktopNavTab.sharedPlaylist ||
          _nav.tab == DesktopNavTab.album ||
          _nav.tab == DesktopNavTab.collection) {
        _nav.goBack();
        return KeyEventResult.handled;
      }
      if (_searchCtrl.text.isNotEmpty || _nav.searchQuery.isNotEmpty) {
        _clearSearch();
        return KeyEventResult.handled;
      }
      if (_searchFocus.hasFocus) {
        _searchFocus.unfocus();
        _shellFocus.requestFocus();
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    final hw = HardwareKeyboard.instance;
    final matched = DesktopLocalHotkeys.instance.matchEvent(
      event,
      ctrl: hw.isControlPressed,
      alt: hw.isAltPressed,
      shift: hw.isShiftPressed,
      meta: hw.isMetaPressed,
      inEditable: inEditable,
    );
    if (matched != null) {
      return _executeLocalHotkey(matched, event);
    }

    final hasModifier =
        hw.isControlPressed || hw.isMetaPressed || hw.isAltPressed;
    if (inEditable || hasModifier) {
      return KeyEventResult.ignored;
    }

    if (key == LogicalKeyboardKey.slash &&
        !hw.isShiftPressed &&
        event is KeyDownEvent) {
      if (_nav.tab != DesktopNavTab.search) {
        _selectTab(DesktopNavTab.search);
      } else {
        _searchFocus.requestFocus();
      }
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  KeyEventResult _executeLocalHotkey(
    LocalHotkeyAction action,
    KeyEvent event,
  ) {
    final isRepeat = event is KeyRepeatEvent;
    switch (action) {
      case LocalHotkeyAction.quickSearch:
        if (isRepeat) return KeyEventResult.ignored;
        if (_nav.tab != DesktopNavTab.search) {
          _selectTab(DesktopNavTab.search);
        } else {
          _searchFocus.requestFocus();
        }
        return KeyEventResult.handled;
      case LocalHotkeyAction.toggleSidebar:
        if (isRepeat) return KeyEventResult.ignored;
        tick();
        if (_nav.tab == DesktopNavTab.player || _nav.fullscreenPlayer) {
          _nav.togglePlayerNav();
        } else {
          _nav.toggleNavHidden();
        }
        return KeyEventResult.handled;
      case LocalHotkeyAction.playPause:
        if (isRepeat) return KeyEventResult.ignored;
        final a = _safeAudio;
        if (a == null) return KeyEventResult.ignored;
        try {
          if (a.player.playing) {
            unawaited(a.pause().catchError((_) {}));
          } else {
            unawaited(a.play().catchError((_) {}));
          }
        } catch (_) {}
        return KeyEventResult.handled;
      case LocalHotkeyAction.prevTrack:
        if (isRepeat) return KeyEventResult.ignored;
        final a = _safeAudio;
        if (a == null) return KeyEventResult.ignored;
        try {
          unawaited(a.skipToPrevious().catchError((_) {}));
        } catch (_) {}
        return KeyEventResult.handled;
      case LocalHotkeyAction.nextTrack:
        if (isRepeat) return KeyEventResult.ignored;
        final a = _safeAudio;
        if (a == null) return KeyEventResult.ignored;
        try {
          unawaited(a.skipToNext().catchError((_) {}));
        } catch (_) {}
        return KeyEventResult.handled;
      case LocalHotkeyAction.seekBack:
      case LocalHotkeyAction.seekForward:
        final a = _safeAudio;
        if (a == null) return KeyEventResult.ignored;
        try {
          final pos = a.player.position;
          final cur = a.current;
          final dur = a.player.duration ??
              (cur != null && cur.durationSec > 0
                  ? Duration(milliseconds: (cur.durationSec * 1000).round())
                  : null);
          final delta = Duration(
            seconds: action == LocalHotkeyAction.seekForward ? 5 : -5,
          );
          var next = pos + delta;
          if (next < Duration.zero) next = Duration.zero;
          if (dur != null && next > dur) next = dur;
          if (action == LocalHotkeyAction.seekBack) {
            DesktopPlayerBarBus.notifyRewind();
          }
          unawaited(a.seek(next).catchError((_) {}));
        } catch (_) {}
        return KeyEventResult.handled;
      case LocalHotkeyAction.volumeUp:
      case LocalHotkeyAction.volumeDown:
        final a = _safeAudio;
        if (a == null) return KeyEventResult.ignored;
        try {
          final curVol = a.masterVolume.value;
          final delta = action == LocalHotkeyAction.volumeUp ? 0.05 : -0.05;
          final nextVol = (curVol + delta).clamp(0.0, 1.0);
          unawaited(a.setMasterVolume(nextVol).catchError((_) {}));
        } catch (_) {}
        return KeyEventResult.handled;
      case LocalHotkeyAction.mute:
        if (isRepeat) return KeyEventResult.ignored;
        final a = _safeAudio;
        if (a == null) return KeyEventResult.ignored;
        try {
          unawaited(a.toggleMute().catchError((_) {}));
        } catch (_) {}
        return KeyEventResult.handled;
      case LocalHotkeyAction.likeTrack:
        if (isRepeat) return KeyEventResult.ignored;
        unawaited(_toggleLikeCurrentTrack());
        return KeyEventResult.handled;
    }
  }

  Future<void> _toggleLikeCurrentTrack() async {
    final a = _safeAudio;
    final cur = a?.current;
    if (cur == null) return;
    await _toggleQuickTrackLike(cur);
  }

  Future<bool> _handleNativeMediaAction(String action) async {
    final a = _safeAudio;
    if (a == null) return false;
    try {
      switch (action) {
        case 'playPause':
          if (a.player.playing) {
            await a.pause();
          } else {
            await a.play();
          }
          return true;
        case 'play':
          await a.play();
          return true;
        case 'pause':
          await a.pause();
          return true;
        case 'next':
        case 'nextTrack':
          await a.skipToNext();
          return true;
        case 'previous':
        case 'prevTrack':
          await a.skipToPrevious();
          return true;
        case 'stop':
          await a.stop();
          return true;
        case 'volumeUp':
          final nextUp = (a.masterVolume.value + 0.05).clamp(0.0, 1.0);
          await a.setMasterVolume(nextUp);
          return true;
        case 'volumeDown':
          final nextDown = (a.masterVolume.value - 0.05).clamp(0.0, 1.0);
          await a.setMasterVolume(nextDown);
          return true;
        case 'mute':
          await a.toggleMute();
          return true;
        case 'likeTrack':
          await _toggleLikeCurrentTrack();
          return true;
      }
    } catch (_) {}
    return false;
  }

  GlobalKey? get _activeNavKey {
    if (_playlistsEditing) return null;
    if (_nav.tab == DesktopNavTab.profile ||
        _nav.tab == DesktopNavTab.account ||
        _nav.tab == DesktopNavTab.notifications ||
        _nav.tab == DesktopNavTab.together ||
        _nav.tab == DesktopNavTab.player ||
        _nav.tab == DesktopNavTab.userProfile ||
        _nav.tab == DesktopNavTab.artist ||
        _nav.tab == DesktopNavTab.sharedPlaylist ||
        _nav.tab == DesktopNavTab.album ||
        _nav.tab == DesktopNavTab.collection) {
      return null;
    }
    if (_nav.tab == DesktopNavTab.library && _nav.activePlaylistId != null) {
      return _playlistKeys[_nav.activePlaylistId!] ??
          (_playlistsExpanded ? null : _navKeys[DesktopNavTab.library]);
    }
    if (_playlistsExpanded && _nav.tab != DesktopNavTab.favorites) {
      return null;
    }
    return _navKeys[_nav.tab];
  }

  @override
  Widget build(BuildContext context) {
    final outerSize = MediaQuery.sizeOf(context);
    final showWinChrome = !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux);
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (e) => DesktopTrackMenuAnchor.lastPointer = e.position,
      child: DesktopNavScope(
      nav: _nav,
      child: ValueListenableBuilder<String>(
        valueListenable: appLang,
        builder: (context, _, _) => ValueListenableBuilder<String>(
          valueListenable: themePreset,
          builder: (context, _, _) => ValueListenableBuilder<AppGradient>(
          valueListenable: appGradient,
          builder: (context, grad, _) => ValueListenableBuilder<double>(
            valueListenable: desktopUiZoom,
            builder: (context, zoom, _) {
              final lava = isLavaGlassPreset();
              final flow = isFlowSurfacePreset();
              final glass = DesktopTokens.isGlass(grad);
              final uiScale = DesktopTokens.computeUiScale(outerSize, zoom);
              final hasSize = outerSize.width > 0 && outerSize.height > 0;
              final applyScale = hasSize && (uiScale - 1.0).abs() > 0.001;
              final logicalSize = applyScale
                  ? Size(
                      outerSize.width / uiScale,
                      outerSize.height / uiScale,
                    )
                  : outerSize;
              final compactNav = logicalSize.width < 1040;
              final topSafePad =
                  showWinChrome ? (34.0 / uiScale) : DesktopTokens.shellPadding;

              Widget shell = ScrollConfiguration(
                behavior: ScrollConfiguration.of(context).copyWith(
                  scrollbars: false,
                ),
                child: Focus(
                  focusNode: _shellFocus,
                  autofocus: true,
                  onKeyEvent: _handleGlobalKey,
                  child: Scaffold(
                    backgroundColor: lava
                        ? LavaGlassPalette.obsidianVoid
                        : (flow
                            ? Theme.of(context).colorScheme.surface
                            : DesktopTokens.shellBackground(
                                context,
                                glass: glass,
                              )),
                    body: ValueListenableBuilder<String?>(
                      valueListenable: _ambientArt,
                      builder: (context, artUrl, shellChild) => lava
                          ? ColoredBox(
                              color: LavaGlassPalette.obsidianVoid,
                              child: shellChild!,
                            )
                          : (flow
                              ? ColoredBox(
                                  color: Theme.of(context).colorScheme.surface,
                                  child: shellChild!,
                                )
                              : DesktopShellBackdrop(
                                  artworkUrl: artUrl,
                                  child: shellChild!,
                                )),
                      child: Stack(
                        clipBehavior: Clip.none,
                        children: [
                          Padding(
                            padding: EdgeInsets.fromLTRB(
                              DesktopTokens.shellPadding,
                              topSafePad,
                              DesktopTokens.shellPadding,
                              DesktopTokens.shellPadding,
                            ),
                            child: Column(
                              children: [
                            const MaintenanceBanner(desktop: true),
                            Expanded(
                              child: Stack(
                                key: _panesStackKey,
                                children: [
                                  if (lava)
                                    Positioned.fill(
                                      child: IgnorePointer(
                                        child: _NavSelector<bool>(
                                          nav: _nav,
                                          selector: (n) =>
                                              n.tab == DesktopNavTab.home,
                                          builder: (context, isHome, _) =>
                                              DesktopCrossPaneLavaBackdrop(
                                            isHomeTab: isHome,
                                          ),
                                        ),
                                      ),
                                    ),
                                  Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                  _NavSelector<(bool, bool, double, bool)>(
                                    nav: _nav,
                                    selector: (n) {
                                      final isPlayerExpanded =
                                          n.tab == DesktopNavTab.player ||
                                              n.fullscreenPlayer;
                                      final effectiveNavOpen = isPlayerExpanded
                                          ? n.playerNavOpen
                                          : !n.navHidden;
                                      final showSide = n.rightSideEnabled &&
                                          n.sideMode != DesktopSideMode.none &&
                                          (!isPlayerExpanded ||
                                              n.playerSideOpen);
                                      final layout = _computePaneLayout(
                                        logicalWidth: logicalSize.width,
                                        compactNav: compactNav,
                                        navOpen: effectiveNavOpen,
                                        sideOpen: showSide,
                                        desiredNavWidth: n.navWidth,
                                        desiredSideWidth: n.sideWidth,
                                      );
                                      return (
                                        effectiveNavOpen,
                                        isPlayerExpanded,
                                        layout.navWidth,
                                        n.railCollapsed,
                                      );
                                    },
                                    builder: (context, state, _) {
                                      final (
                                        effectiveNavOpen,
                                        isPlayerExpanded,
                                        effectiveNavW,
                                        railCollapsed,
                                      ) = state;
                                      final isCollapsed = compactNav
                                          ? !_narrowExpanded
                                          : (isPlayerExpanded
                                              ? false
                                              : railCollapsed);
                                      final expandedTargetW = compactNav
                                          ? math.min(
                                              224.0,
                                              math.max(
                                                DesktopTokens.navCompactWidth,
                                                logicalSize.width -
                                                    _minMainPaneWidth -
                                                    40,
                                              ),
                                            )
                                          : effectiveNavW;
                                      final targetExpandT =
                                          isCollapsed ? 0.0 : 1.0;
                                      final railAnimOff = _draggingNav ||
                                          isPlayerExpanded ||
                                          isAnimationsOff ||
                                          !TickerMode.valuesOf(context).enabled;
                                      final railDur = railAnimOff
                                          ? Duration.zero
                                          : const Duration(milliseconds: 240);
                                      return TweenAnimationBuilder<double>(
                                        tween:
                                            Tween<double>(end: targetExpandT),
                                        duration: railDur,
                                        curve:
                                            const Cubic(0.18, 1.0, 0.28, 1.0),
                                        builder: (context, expandT, _) {
                                          final animatedNavW = _draggingNav
                                              ? effectiveNavW
                                              : lerpDouble(
                                                  DesktopTokens.navCompactWidth,
                                                  expandedTargetW,
                                                  expandT,
                                                )!;
                                          final showResizer =
                                              !compactNav && !isCollapsed;
                                          return DesktopCollapsibleSidePane(
                                            open: effectiveNavOpen,
                                            width: animatedNavW +
                                                DesktopTokens.shellGap,
                                            fromLeft: true,
                                            dragging: _draggingNav ||
                                                (expandT > 0.005 &&
                                                    expandT < 0.995),
                                            child: Row(
                                              crossAxisAlignment:
                                                  CrossAxisAlignment.stretch,
                                              children: [
                                                Expanded(
                                                  child: RepaintBoundary(
                                                    child: _buildSidebar(
                                                      context,
                                                      glass: glass,
                                                      compact:
                                                          animatedNavW < 156.0,
                                                      expandT: expandT,
                                                      inPlayer:
                                                          isPlayerExpanded,
                                                      onToggleCollapse: () {
                                                        tick();
                                                        if (isPlayerExpanded) {
                                                          if (_playlistsExpanded ||
                                                              _playlistsEditing) {
                                                            setState(() {
                                                              _playlistsExpanded =
                                                                  false;
                                                              _playlistsEditing =
                                                                  false;
                                                            });
                                                          }
                                                          _nav.setPlayerNavOpen(
                                                            false,
                                                          );
                                                        } else if (compactNav) {
                                                          setState(() {
                                                            _narrowExpanded =
                                                                !_narrowExpanded;
                                                            if (!_narrowExpanded) {
                                                              _playlistsExpanded =
                                                                  false;
                                                              _playlistsEditing =
                                                                  false;
                                                            }
                                                          });
                                                        } else {
                                                          final nextCollapsed =
                                                              !railCollapsed;
                                                          if (nextCollapsed &&
                                                              (_playlistsExpanded ||
                                                                  _playlistsEditing)) {
                                                            setState(() {
                                                              _playlistsExpanded =
                                                                  false;
                                                              _playlistsEditing =
                                                                  false;
                                                            });
                                                          }
                                                          _nav.setRailCollapsed(
                                                            nextCollapsed,
                                                          );
                                                        }
                                                      },
                                                      lava: lava,
                                                    ),
                                                  ),
                                                ),
                                                if (!showResizer)
                                                  const SizedBox(
                                                    width:
                                                        DesktopTokens.shellGap,
                                                  )
                                                else
                                                  _DesktopColumnResizer(
                                                    key: const ValueKey(
                                                      'desktop_nav_resizer',
                                                    ),
                                                    width:
                                                        DesktopTokens.shellGap,
                                                    onDragStart: () {
                                                      _dragNavWidth =
                                                          effectiveNavW;
                                                      if (mounted &&
                                                          !_draggingNav) {
                                                        setState(
                                                          () => _draggingNav =
                                                              true,
                                                        );
                                                      }
                                                    },
                                                    onDragDelta: (dx) {
                                                      final inExpandedPlayer =
                                                          _nav.tab ==
                                                                  DesktopNavTab
                                                                      .player ||
                                                              _nav.fullscreenPlayer;
                                                      final liveNavOpen =
                                                          inExpandedPlayer
                                                              ? _nav
                                                                  .playerNavOpen
                                                              : !_nav.navHidden;
                                                      final showSide = _nav
                                                              .rightSideEnabled &&
                                                          _nav.sideMode !=
                                                              DesktopSideMode
                                                                  .none &&
                                                          (!inExpandedPlayer ||
                                                              _nav.playerSideOpen);
                                                      final liveLayout =
                                                          _computePaneLayout(
                                                        logicalWidth:
                                                            logicalSize.width,
                                                        compactNav: compactNav,
                                                        navOpen: liveNavOpen,
                                                        sideOpen: showSide,
                                                        desiredNavWidth:
                                                            _nav.navWidth,
                                                        desiredSideWidth:
                                                            _nav.sideWidth,
                                                      );
                                                      _dragNavWidth =
                                                          (_dragNavWidth + dx)
                                                              .clamp(
                                                                DesktopTokens
                                                                    .navMinWidth,
                                                                liveLayout
                                                                    .maxNavWidth,
                                                              )
                                                              .toDouble();
                                                      _nav.setNavWidth(
                                                        _dragNavWidth,
                                                      );
                                                    },
                                                    onDragEnd: () {
                                                      if (mounted &&
                                                          _draggingNav) {
                                                        setState(
                                                          () => _draggingNav =
                                                              false,
                                                        );
                                                      }
                                                      _nav.setNavWidth(
                                                        _dragNavWidth,
                                                        persist: true,
                                                      );
                                                    },
                                                    onDoubleTap: () {
                                                      tick();
                                                      _nav.resetNavWidth();
                                                    },
                                                  ),
                                              ],
                                            ),
                                          );
                                        },
                                      );
                                    },
                                  ),
                                  Expanded(
                                    child: RepaintBoundary(
                                      child: _buildMainPane(
                                        context,
                                        glass: glass,
                                        lava: lava,
                                      ),
                                    ),
                                  ),
                                  _NavSelector<(bool, double)>(
                                    nav: _nav,
                                    selector: (n) {
                                      final isPlayerExpanded =
                                          n.tab == DesktopNavTab.player ||
                                              n.fullscreenPlayer;
                                      final effectiveNavOpen = isPlayerExpanded
                                          ? n.playerNavOpen
                                          : !n.navHidden;
                                      final showSide = n.rightSideEnabled &&
                                          n.sideMode != DesktopSideMode.none &&
                                          (!isPlayerExpanded ||
                                              n.playerSideOpen);
                                      final layout = _computePaneLayout(
                                        logicalWidth: logicalSize.width,
                                        compactNav: compactNav,
                                        navOpen: effectiveNavOpen,
                                        sideOpen: showSide,
                                        desiredNavWidth: n.navWidth,
                                        desiredSideWidth: n.sideWidth,
                                      );
                                      return (showSide, layout.sideWidth);
                                    },
                                    child: RepaintBoundary(
                                      child: lava
                                          ? LavaGlassPane(
                                              borderRadius:
                                                  DesktopTokens.panelRadius,
                                              isCenterStage: false,
                                              child: Material(
                                                type: MaterialType.transparency,
                                                child: DesktopSidePanel(
                                                  nav: _nav,
                                                ),
                                              ),
                                            )
                                          : DecoratedBox(
                                              decoration:
                                                  DesktopTokens.panelDecoration(
                                                context,
                                                color:
                                                    DesktopTokens.sideSurface(
                                                  context,
                                                  glass: glass,
                                                ),
                                                glass: glass,
                                              ),
                                              child: ClipRect(
                                                child: Material(
                                                  type:
                                                      MaterialType.transparency,
                                                  child: DesktopSidePanel(
                                                    nav: _nav,
                                                  ),
                                                ),
                                              ),
                                            ),
                                    ),
                                    builder: (context, state, sideChild) {
                                      final (showSide, effectiveSideW) = state;
                                      return DesktopCollapsibleSidePane(
                                        open: showSide,
                                        width: effectiveSideW +
                                            DesktopTokens.shellGap,
                                        fromLeft: false,
                                        dragging: _draggingSide,
                                        child: Row(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.stretch,
                                          children: [
                                            _DesktopColumnResizer(
                                              key: const ValueKey(
                                                'desktop_side_resizer',
                                              ),
                                              width: DesktopTokens.shellGap,
                                              onDragStart: () {
                                                _dragSideWidth = effectiveSideW;
                                                if (mounted && !_draggingSide) {
                                                  setState(
                                                    () => _draggingSide = true,
                                                  );
                                                }
                                              },
                                              onDragDelta: (dx) {
                                                final inExpandedPlayer =
                                                    _nav.tab ==
                                                            DesktopNavTab
                                                                .player ||
                                                        _nav.fullscreenPlayer;
                                                final liveNavOpen =
                                                    inExpandedPlayer
                                                        ? _nav.playerNavOpen
                                                        : !_nav.navHidden;
                                                final liveLayout =
                                                    _computePaneLayout(
                                                  logicalWidth:
                                                      logicalSize.width,
                                                  compactNav: compactNav,
                                                  navOpen: liveNavOpen,
                                                  sideOpen: true,
                                                  desiredNavWidth:
                                                      _nav.navWidth,
                                                  desiredSideWidth:
                                                      _nav.sideWidth,
                                                );
                                                _dragSideWidth =
                                                    (_dragSideWidth - dx)
                                                        .clamp(
                                                          DesktopTokens
                                                              .sideMinWidth,
                                                          liveLayout
                                                              .maxSideWidth,
                                                        )
                                                        .toDouble();
                                                _nav.setSideWidth(
                                                  _dragSideWidth,
                                                );
                                              },
                                              onDragEnd: () {
                                                if (mounted && _draggingSide) {
                                                  setState(
                                                    () => _draggingSide = false,
                                                  );
                                                }
                                                _nav.setSideWidth(
                                                  _dragSideWidth,
                                                  persist: true,
                                                );
                                              },
                                              onDoubleTap: () {
                                                tick();
                                                _nav.resetSideWidth();
                                              },
                                            ),
                                            Expanded(child: sideChild!),
                                          ],
                                        ),
                                      );
                                    },
                                  ),
                                ],
                              ),
                                  Positioned.fill(
                                    child: IgnorePointer(
                                      child: _NavSelector<bool>(
                                        nav: _nav,
                                        selector: (n) =>
                                            n.tab == DesktopNavTab.home,
                                        builder: (context, isHome, _) =>
                                            DesktopCrossPaneSilkWaveOverlay(
                                          isHomeTab: isHome,
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            _NavSelector<bool>(
                              nav: _nav,
                              selector: (n) =>
                                  n.tab != DesktopNavTab.player &&
                                  !n.fullscreenPlayer,
                              builder: (context, showBar, _) => showBar
                                  ? const SizedBox(
                                      height: DesktopTokens.barHeight +
                                          DesktopTokens.shellGap,
                                    )
                                  : const SizedBox.shrink(),
                            ),
                          ],
                        ),
                      ),
                          Positioned(
                            left: DesktopTokens.shellPadding,
                            right: DesktopTokens.shellPadding,
                            bottom: math.max(
                              0.0,
                              DesktopTokens.shellPadding -
                                  DesktopPlayerBar.defaultBottomHeadroom,
                            ),
                            child: _NavSelector<bool>(
                              nav: _nav,
                              selector: (n) =>
                                  n.tab != DesktopNavTab.player &&
                                  !n.fullscreenPlayer,
                              child: RepaintBoundary(
                                child: DesktopPlayerBar(
                                  nav: _nav,
                                  flush: true,
                                  topHeadroom:
                                      DesktopPlayerBar.defaultTopHeadroom,
                                  bottomHeadroom:
                                      DesktopPlayerBar.defaultBottomHeadroom,
                                  onOpenTogether: () => unawaited(
                                    showDesktopTogetherDialog(
                                      context,
                                    ),
                                  ),
                                ),
                              ),
                              builder: (context, showBar, barChild) => showBar
                                  ? barChild!
                                  : const SizedBox.shrink(),
                            ),
                          ),
                          const Positioned.fill(child: SnowOverlay()),
                        ],
                      ),
                    ),
                  ),
                ),
              );

              if (applyScale) {
                final innerShell = shell;
                shell = SizedBox.expand(
                  child: FittedBox(
                    fit: BoxFit.fill,
                    alignment: Alignment.topLeft,
                    child: SizedBox(
                      width: logicalSize.width,
                      height: logicalSize.height,
                      child: Builder(
                        builder: (ctx) {
                          final mq = MediaQuery.of(ctx);
                          return MediaQuery(
                            data: mq.copyWith(
                              size: logicalSize,
                              devicePixelRatio: mq.devicePixelRatio * uiScale,
                              padding: mq.padding / uiScale,
                              viewPadding: mq.viewPadding / uiScale,
                              viewInsets: mq.viewInsets / uiScale,
                            ),
                            child: innerShell,
                          );
                        },
                      ),
                    ),
                  ),
                );
              }

              final winSvc = WinPlatformService.instance;
              return ListenableBuilder(
                listenable: Listenable.merge([
                  winSvc.hiddenToTray,
                  winSvc.windowMinimized,
                  winSvc.windowFocused,
                  winSvc.userIdle,
                  animPausePolicy,
                ]),
                builder: (context, _) {
                  final windowVisible = winSvc.isWindowVisible;
                  final enableTickers =
                      animPausePolicy.value == AnimPausePolicy.never
                          ? true
                          : windowVisible;
                  return Listener(
                    behavior: HitTestBehavior.translucent,
                    onPointerDown: (_) {
                      if (winSvc.hiddenToTray.value) {
                        winSvc.hiddenToTray.value = false;
                      }
                      if (winSvc.windowMinimized.value) {
                        winSvc.windowMinimized.value = false;
                      }
                      if (!winSvc.windowFocused.value) {
                        winSvc.windowFocused.value = true;
                      }
                      winSvc.markUserActivity();
                    },
                    onPointerMove: (_) {
                      if (winSvc.hiddenToTray.value) {
                        winSvc.hiddenToTray.value = false;
                      }
                      if (winSvc.windowMinimized.value) {
                        winSvc.windowMinimized.value = false;
                      }
                      winSvc.markUserActivity();
                    },
                    onPointerHover: (_) {
                      if (winSvc.hiddenToTray.value) {
                        winSvc.hiddenToTray.value = false;
                      }
                      if (winSvc.windowMinimized.value) {
                        winSvc.windowMinimized.value = false;
                      }
                      winSvc.markUserActivity();
                    },
                    onPointerSignal: (_) => winSvc.markUserActivity(),
                    child: TickerMode(
                      enabled: enableTickers,
                      child: ValueListenableBuilder<bool>(
                        valueListenable: winSvc.miniPlayerActive,
                        builder: (context, miniActive, _) {
                          if (miniActive) {
                            return const DesktopMiniPlayerView();
                          }
                          return DesktopSmoothScrollWrapper(
                            child: showWinChrome
                                ? DesktopWindowFrame(child: shell)
                                : shell,
                          );
                        },
                      ),
                    ),
                  );
                },
              );
            },
          ),
        ),
        ),
      ),
    ),
    );
  }

  Widget _buildSidebar(
    BuildContext context, {
    required bool glass,
    required bool compact,
    double expandT = 1.0,
    bool inPlayer = false,
    required VoidCallback onToggleCollapse,
    bool lava = false,
  }) {
    final cs = Theme.of(context).colorScheme;
    final isLight = Theme.of(context).brightness == Brightness.light;
    final activeNavFg = lava ? LavaGlassPalette.satinWhite : cs.onSurface;
    final labelAlpha = ((expandT - 0.45) / 0.50).clamp(0.0, 1.0);
    final showText = !compact && expandT > 0.02;

    Widget navRow({
      GlobalKey? itemKey,
      required IconData icon,
      required IconData activeIcon,
      PolyIconKind? minimalIcon,
      required String label,
      required bool active,
      required VoidCallback onTap,
      Widget? trailing,
    }) {
      final fg = active
          ? activeNavFg
          : cs.onSurfaceVariant.withValues(alpha: isLight ? 0.82 : 0.78);
      final iconWidget = minimalIcon != null
          ? PolyMinimalIcon(
              minimalIcon,
              size: 17.5,
              color: fg,
              active: active,
            )
          : DesktopLiveIcon(
              icon: icon,
              activeIcon: activeIcon,
              active: active,
              size: 19,
              color: fg,
              activeColor: activeNavFg,
            );
      final pill = KeyedSubtree(
        key: itemKey,
        child: DesktopTapScale(
          pressedScale: 0.975,
          child: InkWell(
            borderRadius: BorderRadius.circular(9),
            splashFactory: NoSplash.splashFactory,
            highlightColor: Colors.transparent,
            hoverColor: active
                ? Colors.transparent
                : cs.onSurface.withValues(alpha: isLight ? 0.055 : 0.055),
            onTap: onTap,
            child: SizedBox(
              height: 36.0,
              child: compact
                  ? Center(child: iconWidget)
                  : Padding(
                      padding: const EdgeInsets.only(left: 11, right: 11),
                      child: Row(
                        children: [
                          SizedBox(
                            width: 20,
                            child: Center(child: iconWidget),
                          ),
                          if (showText)
                            Expanded(
                              child: Opacity(
                                opacity: labelAlpha,
                                child: Row(
                                  children: [
                                    const SizedBox(width: 11),
                                    Expanded(
                                      child: Text(
                                        label,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        softWrap: false,
                                        style: TextStyle(
                                          fontFamily: 'Onest',
                                          fontFamilyFallback: polyFontFallback,
                                          fontSize: 13.5,
                                          letterSpacing: -0.1,
                                          fontWeight: active
                                              ? FontWeight.w600
                                              : FontWeight.w500,
                                          color: fg,
                                        ),
                                      ),
                                    ),
                                    ?trailing,
                                  ],
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
            ),
          ),
        ),
      );
      if (!compact) return pill;
      return Tooltip(message: label, child: pill);
    }

    Widget sectionDivider() => SizedBox(height: compact ? 10 : 14);

    Widget sectionHeader(String title) => Padding(
          padding: const EdgeInsets.fromLTRB(11, 2, 8, 6),
          child: Text(
            title.toUpperCase(),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              letterSpacing: 1.35,
              color: cs.onSurfaceVariant.withValues(alpha: 0.56),
            ),
          ),
        );

    final sidebarBody = Material(
          type: MaterialType.transparency,
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              compact ? 10 : 12,
              14,
              compact ? 10 : 12,
              12,
            ),
            child: _NavSelector<(DesktopNavTab, String?)>(
              nav: _nav,
              selector: (n) => (n.tab, n.activePlaylistId),
              builder: (context, _, _) {
                final activeKey = _activeNavKey;
                final logoMark = SizedBox(
                  width: 26,
                  height: 26,
                  child: Center(
                    child: PolyStarburstMark(
                      size: 24,
                      color: lava ? LavaGlassPalette.satinWhite : cs.onSurface,
                    ),
                  ),
                );
                final compactLogoExpandButton = Tooltip(
                  message: inPlayer
                      ? tr('Скрыть боковую панель')
                      : tr('Развернуть панель'),
                  child: DesktopTapScale(
                    pressedScale: 0.94,
                    child: Material(
                      key: const ValueKey('desktop_sidebar_collapse_toggle'),
                      color: Colors.transparent,
                      borderRadius: BorderRadius.circular(9),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        key: const ValueKey('desktop_sidebar_logo_expand'),
                        mouseCursor: SystemMouseCursors.click,
                        splashFactory: NoSplash.splashFactory,
                        highlightColor: Colors.transparent,
                        hoverColor: cs.onSurface
                            .withValues(alpha: isLight ? 0.07 : 0.08),
                        onTap: onToggleCollapse,
                        child: SizedBox(
                          width: 40,
                          height: 36,
                          child: Center(child: logoMark),
                        ),
                      ),
                    ),
                  ),
                );
                final collapseToggleButton = Tooltip(
                  message: inPlayer
                      ? tr('Скрыть боковую панель')
                      : tr('Свернуть'),
                  child: Material(
                    color: Colors.transparent,
                    borderRadius: BorderRadius.circular(8),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      key: const ValueKey('desktop_sidebar_collapse_toggle'),
                      mouseCursor: SystemMouseCursors.click,
                      hoverColor: cs.onSurface.withValues(alpha: 0.08),
                      onTap: onToggleCollapse,
                      child: SizedBox.square(
                        dimension: 28,
                        child: Center(
                          child: Icon(
                            Icons.chevron_left_rounded,
                            color: cs.onSurfaceVariant,
                            size: 19,
                          ),
                        ),
                      ),
                    ),
                  ),
                );
                final playlistEntries = _orderedPlaylistEntries();
                final newPlaylistBtn = navRow(
                  icon: Icons.add_rounded,
                  activeIcon: Icons.add_rounded,
                  minimalIcon: PolyIconKind.plus,
                  label: tr('Новый плейлист'),
                  active: false,
                  onTap: _showCreatePlaylistDialog,
                );
                final expandAnimOff = isAnimationsOff ||
                    !TickerMode.valuesOf(context).enabled;
                final expandAnimDur = expandAnimOff
                    ? Duration.zero
                    : const Duration(milliseconds: 200);
                final playlistsExpandedNow = _playlistsExpanded && !compact;
                final playlistsEditingNow = _playlistsEditing && !compact;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: EdgeInsets.fromLTRB(
                        compact ? 0 : 10,
                        0,
                        compact ? 0 : 4,
                        12,
                      ),
                      child: compact
                          ? SizedBox(
                              height: 36,
                              child: Center(child: compactLogoExpandButton),
                            )
                          : SizedBox(
                              height: 36,
                              child: Row(
                                children: [
                                  logoMark,
                                  if (showText)
                                    Expanded(
                                      child: Opacity(
                                        opacity: labelAlpha,
                                        child: LayoutBuilder(
                                          builder: (context, constraints) {
                                            final showToggle =
                                                constraints.maxWidth >= 56.0;
                                            return Row(
                                              children: [
                                                const SizedBox(width: 10),
                                                Expanded(
                                                  child: Text(
                                                    'Poly Music',
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    softWrap: false,
                                                    style: TextStyle(
                                                      fontSize: 15.5,
                                                      fontWeight:
                                                          FontWeight.w700,
                                                      letterSpacing: -0.32,
                                                      color: cs.onSurface,
                                                    ),
                                                  ),
                                                ),
                                                if (showToggle)
                                                  collapseToggleButton,
                                              ],
                                            );
                                          },
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                    ),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (playlistsExpandedNow) ...[
                            _buildExpandedPlaylistsBar(context, cs: cs),
                            sectionHeader(tr('Плейлисты')),
                          ],
                          Expanded(
                            child: (playlistsExpandedNow && playlistsEditingNow)
                                ? _buildEditablePlaylistsList(
                                    context,
                                    entries: playlistEntries,
                                    shrinkWrap: false,
                                    footer: newPlaylistBtn,
                                  )
                                : SingleChildScrollView(
                                    child: DesktopNavGlider(
                                      activeKey: activeKey,
                                      borderRadius: 9.0,
                                      color: lava
                                          ? Colors.white
                                              .withValues(alpha: 0.072)
                                          : (isLight
                                              ? Colors.black
                                                  .withValues(alpha: 0.075)
                                              : Colors.white
                                                  .withValues(alpha: 0.09)),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.stretch,
                                        children: [
                                          AnimatedSize(
                                            duration: expandAnimDur,
                                            curve: Curves.easeOutCubic,
                                            alignment: Alignment.topCenter,
                                            child: playlistsExpandedNow
                                                ? const SizedBox.shrink()
                                                : Column(
                                                    crossAxisAlignment:
                                                        CrossAxisAlignment
                                                            .stretch,
                                                    mainAxisSize:
                                                        MainAxisSize.min,
                                                    children: [
                                                      navRow(
                                                        itemKey: _navKeys[
                                                            DesktopNavTab.home],
                                                        icon:
                                                            Icons.home_outlined,
                                                        activeIcon:
                                                            Icons.home_rounded,
                                                        minimalIcon:
                                                            PolyIconKind.home,
                                                        label: tr('Главная'),
                                                        active: _nav.tab ==
                                                            DesktopNavTab.home,
                                                        onTap: () => _selectTab(
                                                          DesktopNavTab.home,
                                                        ),
                                                      ),
                                                      navRow(
                                                        itemKey: _navKeys[
                                                            DesktopNavTab
                                                                .search],
                                                        icon: Icons
                                                            .search_rounded,
                                                        activeIcon: Icons
                                                            .search_rounded,
                                                        minimalIcon:
                                                            PolyIconKind.search,
                                                        label: tr('Поиск'),
                                                        active: _nav.tab ==
                                                            DesktopNavTab
                                                                .search,
                                                        onTap: () => _selectTab(
                                                          DesktopNavTab.search,
                                                        ),
                                                      ),
                                                      navRow(
                                                        itemKey: _navKeys[
                                                            DesktopNavTab
                                                                .library],
                                                        icon: Icons
                                                            .library_music_outlined,
                                                        activeIcon: Icons
                                                            .library_music_rounded,
                                                        minimalIcon:
                                                            PolyIconKind
                                                                .library,
                                                        label: tr('Медиатека'),
                                                        active: _nav.tab ==
                                                                DesktopNavTab
                                                                    .library &&
                                                            _nav.activePlaylistId ==
                                                                null,
                                                        onTap: () => _selectTab(
                                                          DesktopNavTab.library,
                                                        ),
                                                      ),
                                                      navRow(
                                                        itemKey: _navKeys[
                                                            DesktopNavTab
                                                                .settings],
                                                        icon: Icons
                                                            .settings_outlined,
                                                        activeIcon: Icons
                                                            .settings_rounded,
                                                        minimalIcon:
                                                            PolyIconKind
                                                                .settings,
                                                        label: tr('Настройки'),
                                                        active: _nav.tab ==
                                                            DesktopNavTab
                                                                .settings,
                                                        onTap: () => _selectTab(
                                                          DesktopNavTab
                                                              .settings,
                                                        ),
                                                      ),
                                                      sectionDivider(),
                                                      if (!compact)
                                                        sectionHeader(
                                                          tr('Ещё'),
                                                        ),
                                                      navRow(
                                                        itemKey: _navKeys[
                                                            DesktopNavTab.week],
                                                        icon: Icons
                                                            .insights_outlined,
                                                        activeIcon: Icons
                                                            .insights_rounded,
                                                        minimalIcon:
                                                            PolyIconKind.week,
                                                        label: tr('Моя неделя'),
                                                        active: _nav.tab ==
                                                            DesktopNavTab.week,
                                                        onTap: () => _selectTab(
                                                          DesktopNavTab.week,
                                                        ),
                                                        trailing: !compact
                                                            ? const _ChromaticDotsBadge()
                                                            : null,
                                                      ),
                                                      navRow(
                                                        itemKey: _navKeys[
                                                            DesktopNavTab
                                                                .history],
                                                        icon: Icons
                                                            .history_rounded,
                                                        activeIcon: Icons
                                                            .history_rounded,
                                                        minimalIcon:
                                                            PolyIconKind
                                                                .history,
                                                        label: tr('История'),
                                                        active: _nav.tab ==
                                                            DesktopNavTab
                                                                .history,
                                                        onTap: () => _selectTab(
                                                          DesktopNavTab.history,
                                                        ),
                                                      ),
                                                      ValueListenableBuilder<
                                                          Map<String,
                                                              dynamic>?>(
                                                        valueListenable:
                                                            Together
                                                                .instance.room,
                                                        builder: (
                                                          context,
                                                          room,
                                                          _,
                                                        ) =>
                                                            ValueListenableBuilder<
                                                                int>(
                                                          valueListenable:
                                                              Together.instance
                                                                  .unreadChat,
                                                          builder: (
                                                            context,
                                                            unread,
                                                            _,
                                                          ) {
                                                            Widget? badge;
                                                            if (unread > 0 &&
                                                                !compact) {
                                                              badge = Container(
                                                                padding:
                                                                    const EdgeInsets
                                                                        .symmetric(
                                                                  horizontal: 7,
                                                                  vertical: 1,
                                                                ),
                                                                decoration:
                                                                    BoxDecoration(
                                                                  color:
                                                                      cs.error,
                                                                  borderRadius:
                                                                      BorderRadius
                                                                          .circular(
                                                                    999,
                                                                  ),
                                                                ),
                                                                child: Text(
                                                                  unread > 99
                                                                      ? '99+'
                                                                      : '$unread',
                                                                  style:
                                                                      TextStyle(
                                                                    fontSize:
                                                                        11,
                                                                    fontWeight:
                                                                        FontWeight
                                                                            .w700,
                                                                    color: cs
                                                                        .onError,
                                                                  ),
                                                                ),
                                                              );
                                                            } else if (room !=
                                                                    null &&
                                                                !compact) {
                                                              badge = Container(
                                                                width: 8,
                                                                height: 8,
                                                                decoration:
                                                                    BoxDecoration(
                                                                  color: cs
                                                                      .primary,
                                                                  shape: BoxShape
                                                                      .circle,
                                                                ),
                                                              );
                                                            }
                                                            return navRow(
                                                              itemKey: _navKeys[
                                                                  DesktopNavTab
                                                                      .together],
                                                              icon: Icons
                                                                  .groups_outlined,
                                                              activeIcon: Icons
                                                                  .groups_rounded,
                                                              minimalIcon:
                                                                  PolyIconKind
                                                                      .together,
                                                              label: tr(
                                                                'Слушать вместе',
                                                              ),
                                                              active: _nav
                                                                      .tab ==
                                                                  DesktopNavTab
                                                                      .together,
                                                              onTap: () {
                                                                tick();
                                                                unawaited(
                                                                  showDesktopTogetherDialog(
                                                                    context,
                                                                  ),
                                                                );
                                                              },
                                                              trailing: badge,
                                                            );
                                                          },
                                                        ),
                                                      ),
                                                      sectionDivider(),
                                                    ],
                                                  ),
                                          ),
                                          if (!compact && !playlistsExpandedNow)
                                            _buildPlaylistsHeader(
                                              context,
                                              cs: cs,
                                            ),
                                          if (playlistsEditingNow)
                                            _buildEditablePlaylistsList(
                                              context,
                                              entries: playlistEntries,
                                              shrinkWrap: true,
                                            )
                                          else
                                            for (final entry in playlistEntries)
                                              if (entry.isFavorites)
                                                _buildFavoritesPlaylistItem(
                                                  context,
                                                  compact: compact,
                                                  pinned: _pinnedPlaylistIds
                                                      .contains(entry.id),
                                                )
                                              else
                                                _buildPlaylistNavItem(
                                                  context,
                                                  playlist: entry.playlist!,
                                                  compact: compact,
                                                  pinned: _pinnedPlaylistIds
                                                      .contains(entry.id),
                                                ),
                                          newPlaylistBtn,
                                        ],
                                      ),
                                    ),
                                  ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                    _buildMeCard(context, glass: glass, compact: compact),
                  ],
                );
              },
            ),
          ),
        );
    if (lava) {
      return LavaGlassPane(
        borderRadius: DesktopTokens.panelRadius,
        isCenterStage: false,
        child: sidebarBody,
      );
    }
    return DecoratedBox(
      decoration: DesktopTokens.panelDecoration(
        context,
        color: DesktopTokens.navSurface(context, glass: glass),
        glass: glass,
      ),
      child: ClipRect(child: sidebarBody),
    );
  }

  Widget _buildPlaylistsDoneButton(
    BuildContext context, {
    required ColorScheme cs,
  }) {
    return Material(
      color: cs.onSurface.withValues(alpha: 0.08),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(6),
        side: BorderSide(
          color: cs.onSurface.withValues(alpha: 0.14),
          width: 1.0,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: const ValueKey('desktop_playlists_done_btn'),
        hoverColor: cs.onSurface.withValues(alpha: 0.12),
        onTap: () {
          tick();
          setState(() => _playlistsEditing = false);
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          child: Text(
            tr('Готово'),
            style: TextStyle(
              fontFamily: 'Onest',
              fontFamilyFallback: polyFontFallback,
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: cs.onSurface,
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPlaylistsMenuButton(
    BuildContext context, {
    required ColorScheme cs,
    required bool expanded,
  }) {
    return PopupMenuButton<String>(
      key: const ValueKey('desktop_playlists_header_menu'),
      tooltip: tr('Ещё'),
      padding: EdgeInsets.zero,
      shape: DesktopTokens.menuShape(context, radius: 12),
      color: DesktopTokens.menuSurface(context),
      surfaceTintColor: Colors.transparent,
      elevation: 10,
      shadowColor: Colors.black.withValues(alpha: 0.55),
      onOpened: () {
        if (mounted) setState(() => _playlistsMenuOpen = true);
      },
      onCanceled: () {
        if (mounted) setState(() => _playlistsMenuOpen = false);
      },
      onSelected: (action) {
        tick();
        if (!mounted) return;
        setState(() {
          _playlistsMenuOpen = false;
          switch (action) {
            case 'edit':
              _playlistsEditing = true;
            case 'expand':
              _playlistsExpanded = true;
            case 'collapse':
              _playlistsExpanded = false;
              _playlistsEditing = false;
          }
        });
      },
      itemBuilder: (ctx) => [
        PopupMenuItem<String>(
          value: 'edit',
          height: 36,
          child: Row(
            children: [
              Icon(Icons.edit_outlined, size: 16, color: cs.onSurface),
              const SizedBox(width: 10),
              Text(
                tr('Изменить'),
                style: TextStyle(fontSize: 13, color: cs.onSurface),
              ),
            ],
          ),
        ),
        PopupMenuItem<String>(
          value: expanded ? 'collapse' : 'expand',
          height: 36,
          child: Row(
            children: [
              Icon(
                expanded
                    ? Icons.unfold_less_rounded
                    : Icons.unfold_more_rounded,
                size: 16,
                color: cs.onSurface,
              ),
              const SizedBox(width: 10),
              Text(
                expanded ? tr('Свернуть') : tr('Развернуть'),
                style: TextStyle(fontSize: 13, color: cs.onSurface),
              ),
            ],
          ),
        ),
      ],
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: _playlistsMenuOpen
                ? cs.onSurface.withValues(alpha: 0.09)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(6),
          ),
          child: SizedBox.square(
            dimension: 24,
            child: Center(
              child: Icon(
                Icons.more_horiz_rounded,
                size: 16,
                color: _playlistsMenuOpen ? cs.onSurface : cs.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPlaylistsHeader(
    BuildContext context, {
    required ColorScheme cs,
  }) {
    return MouseRegion(
      onEnter: (_) {
        if (!_playlistsHeaderHovered && mounted) {
          setState(() => _playlistsHeaderHovered = true);
        }
      },
      onExit: (_) {
        if (_playlistsHeaderHovered && mounted) {
          setState(() => _playlistsHeaderHovered = false);
        }
      },
      child: Container(
        key: const ValueKey('desktop_playlists_header'),
        color: Colors.transparent,
        height: 28,
        padding: const EdgeInsets.fromLTRB(11, 0, 4, 0),
        child: Row(
          children: [
            Expanded(
              child: Text(
                tr('Плейлисты').toUpperCase(),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 1.35,
                  color: cs.onSurfaceVariant.withValues(alpha: 0.56),
                ),
              ),
            ),
            if (_playlistsEditing)
              _buildPlaylistsDoneButton(context, cs: cs)
            else if (_playlistsHeaderHovered || _playlistsMenuOpen)
              _buildPlaylistsMenuButton(context, cs: cs, expanded: false),
          ],
        ),
      ),
    );
  }

  Widget _buildExpandedPlaylistsBar(
    BuildContext context, {
    required ColorScheme cs,
  }) {
    return Container(
      key: const ValueKey('desktop_playlists_expanded_bar'),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: cs.onSurface.withValues(alpha: 0.08),
            width: 1.0,
          ),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: Material(
                color: Colors.transparent,
                borderRadius: BorderRadius.circular(7),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  key: const ValueKey('desktop_playlists_collapse_btn'),
                  hoverColor: cs.onSurface.withValues(alpha: 0.075),
                  onTap: () {
                    tick();
                    setState(() {
                      _playlistsExpanded = false;
                      _playlistsEditing = false;
                    });
                  },
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 5,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.keyboard_arrow_down_rounded,
                          size: 17,
                          color: cs.onSurface,
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            tr('Свернуть'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            softWrap: false,
                            style: TextStyle(
                              fontFamily: 'Onest',
                              fontFamilyFallback: polyFontFallback,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: cs.onSurface,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 6),
          if (_playlistsEditing)
            _buildPlaylistsDoneButton(context, cs: cs)
          else
            _buildPlaylistsMenuButton(context, cs: cs, expanded: true),
        ],
      ),
    );
  }

  Widget _buildPlaylistEntryLeading(
    BuildContext context, {
    required _SidebarPlaylistEntry entry,
    required bool active,
  }) {
    final cs = Theme.of(context).colorScheme;
    if (entry.isFavorites) {
      return DecoratedBox(
        decoration: BoxDecoration(
          color: cs.onSurface.withValues(alpha: active ? 0.14 : 0.08),
          borderRadius: BorderRadius.circular(5),
          border: Border.all(
            color: cs.onSurface.withValues(alpha: active ? 0.22 : 0.12),
            width: 1.0,
          ),
        ),
        child: SizedBox.square(
          dimension: 22,
          child: Center(
            child: Icon(
              Icons.favorite_rounded,
              size: 13,
              color:
                  active ? cs.onSurface : cs.onSurface.withValues(alpha: 0.86),
            ),
          ),
        ),
      );
    }
    final p = entry.playlist!;
    final fg = active
        ? cs.onSurface
        : cs.onSurfaceVariant.withValues(alpha: 0.80);
    final art = TileOrder.instance.playlistCover(p.id) ??
        (p.tracks.isNotEmpty ? p.tracks.first.artwork : null);
    return ClipRRect(
      borderRadius: BorderRadius.circular(5),
      child: SizedBox.square(
        dimension: 22,
        child: art != null && art.isNotEmpty
            ? artImage(art, size: 22)
            : DecoratedBox(
                decoration: BoxDecoration(
                  color: active
                      ? cs.onSurface.withValues(alpha: 0.14)
                      : cs.surfaceContainerHighest,
                ),
                child: Icon(Icons.queue_music_rounded, size: 14, color: fg),
              ),
      ),
    );
  }

  Widget _buildEditablePlaylistsList(
    BuildContext context, {
    required List<_SidebarPlaylistEntry> entries,
    required bool shrinkWrap,
    Widget? footer,
  }) {
    final cs = Theme.of(context).colorScheme;
    return ReorderableListView.builder(
      key: const ValueKey('desktop_playlists_reorder_list'),
      shrinkWrap: shrinkWrap,
      physics: shrinkWrap ? const NeverScrollableScrollPhysics() : null,
      buildDefaultDragHandles: false,
      footer: footer,
      onReorderItem: _reorderPlaylistEntries,
      proxyDecorator: (child, index, animation) {
        return AnimatedBuilder(
          animation: animation,
          builder: (context, child) {
            final t = Curves.easeInOut.transform(animation.value);
            return Material(
              color: Color.lerp(
                Colors.transparent,
                DesktopTokens.menuSurface(context),
                t,
              ),
              elevation: lerpDouble(0, 8, t)!,
              shadowColor: Colors.black.withValues(alpha: 0.45),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(9),
                side: BorderSide(
                  color: cs.onSurface.withValues(alpha: 0.16 * t),
                  width: 1.0,
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: child,
            );
          },
          child: child,
        );
      },
      itemCount: entries.length,
      itemBuilder: (context, index) {
        final entry = entries[index];
        final pinned = _pinnedPlaylistIds.contains(entry.id);
        final title = entry.isFavorites ? tr('Любимое') : entry.playlist!.name;
        return SizedBox(
          key: ValueKey<String>('sidebar_pl_edit_${entry.id}'),
          height: 40,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Row(
              children: [
                ReorderableDragStartListener(
                  index: index,
                  child: MouseRegion(
                    cursor: SystemMouseCursors.grab,
                    child: SizedBox(
                      key: ValueKey<String>('sidebar_pl_drag_${entry.id}'),
                      width: 22,
                      height: 34,
                      child: Center(
                        child: Icon(
                          Icons.drag_indicator_rounded,
                          size: 15,
                          color: cs.onSurfaceVariant.withValues(alpha: 0.58),
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                _buildPlaylistEntryLeading(
                  context,
                  entry: entry,
                  active: false,
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: 'Onest',
                      fontFamilyFallback: polyFontFallback,
                      fontSize: 13.5,
                      fontWeight: pinned ? FontWeight.w600 : FontWeight.w500,
                      color: cs.onSurface.withValues(alpha: 0.90),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Tooltip(
                  message: pinned ? tr('Открепить') : tr('Закрепить'),
                  child: Material(
                    color: pinned
                        ? cs.onSurface.withValues(alpha: 0.10)
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(7),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      key: ValueKey<String>('sidebar_pl_pin_${entry.id}'),
                      hoverColor: cs.onSurface.withValues(alpha: 0.08),
                      onTap: () => _togglePinPlaylistEntry(entry.id),
                      child: SizedBox.square(
                        dimension: 26,
                        child: Center(
                          child: Icon(
                            pinned
                                ? Icons.push_pin_rounded
                                : Icons.push_pin_outlined,
                            size: 14.5,
                            color: pinned
                                ? cs.onSurface
                                : cs.onSurfaceVariant.withValues(alpha: 0.56),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildFavoritesPlaylistItem(
    BuildContext context, {
    required bool compact,
    required bool pinned,
  }) {
    final active = _nav.tab == DesktopNavTab.favorites;
    return _FavoritesPlaylistRow(
      itemKey: _navKeys[DesktopNavTab.favorites]!,
      compact: compact,
      active: active,
      trackCount: _favoritesCount,
      pinned: pinned,
      onTap: () => _selectTab(DesktopNavTab.favorites),
    );
  }

  Widget _buildPlaylistNavItem(
    BuildContext context, {
    required PlaylistInfo playlist,
    required bool compact,
    required bool pinned,
  }) {
    final active = _nav.tab == DesktopNavTab.library &&
        _nav.activePlaylistId == playlist.id;
    final key = _playlistKeys.putIfAbsent(playlist.id, GlobalKey.new);
    return _PlaylistNavRow(
      itemKey: key,
      playlist: playlist,
      compact: compact,
      active: active,
      pinned: pinned,
      onTap: () => _openPlaylist(playlist.id),
      onPlay: () => unawaited(_playPlaylist(playlist)),
      onTogglePin: () => _togglePinPlaylistEntry(playlist.id),
      onRename: () => unawaited(_renamePlaylist(playlist)),
      onShare: () => unawaited(sharePlaylist(context, playlist)),
      onDelete: () => unawaited(_deletePlaylist(playlist)),
    );
  }

  Widget _buildMeCard(
    BuildContext context, {
    required bool glass,
    required bool compact,
  }) {
    final cs = Theme.of(context).colorScheme;
    final active = _nav.tab == DesktopNavTab.profile ||
        _nav.tab == DesktopNavTab.account;
    return ValueListenableBuilder<Account?>(
      valueListenable: Api.instance.account,
      builder: (context, acc, _) {
        final isLight = Theme.of(context).brightness == Brightness.light;
        final bg = active
            ? (isLight
                ? Colors.black.withValues(alpha: 0.075)
                : Colors.white.withValues(alpha: 0.09))
            : Colors.transparent;
        final fg = cs.onSurface;
        final subColor = cs.onSurfaceVariant.withValues(alpha: 0.78);
        final sub = (acc?.username != null && acc!.username!.isNotEmpty)
            ? '@${acc.username}'
            : tr('Профиль');

        final card = Container(
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(
                color: cs.onSurface.withValues(alpha: 0.08),
                width: 1.0,
              ),
            ),
          ),
          padding: const EdgeInsets.only(top: 8),
          child: Material(
            color: bg,
            borderRadius: BorderRadius.circular(10),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              key: const ValueKey('desktop_me_card'),
              borderRadius: BorderRadius.circular(10),
              hoverColor: cs.onSurface.withValues(alpha: 0.055),
              onTap: () => _selectTab(DesktopNavTab.profile),
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: compact ? 4 : 8,
                  vertical: 7,
                ),
                child: compact
                    ? Center(child: AccountAvatar(account: acc, radius: 16))
                    : Row(
                        children: [
                          AccountAvatar(account: acc, radius: 16),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                AccountName(
                                  account: acc,
                                  style: TextStyle(
                                    fontWeight: FontWeight.w600,
                                    fontSize: 13,
                                    color: fg,
                                  ),
                                ),
                                const SizedBox(height: 1),
                                Row(
                                  children: [
                                    Container(
                                      width: 6,
                                      height: 6,
                                      decoration: const BoxDecoration(
                                        color: DesktopTokens.ok,
                                        shape: BoxShape.circle,
                                      ),
                                    ),
                                    const SizedBox(width: 5),
                                    Expanded(
                                      child: Text(
                                        sub,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: subColor,
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                          Icon(
                            Icons.chevron_right_rounded,
                            size: 16,
                            color: active ? fg : subColor,
                          ),
                        ],
                      ),
              ),
            ),
          ),
        );
        return compact
            ? Tooltip(message: acc?.title ?? tr('Профиль'), child: card)
            : card;
      },
    );
  }

  static FlowPlasmaTarget _plasmaTargetForTab(
    DesktopNavTab tab, {
    bool profileHasBanner = false,
    bool accountHasBanner = false,
  }) =>
      switch (tab) {
        DesktopNavTab.home => FlowPlasmaTarget.home,
        DesktopNavTab.search => FlowPlasmaTarget.search,
        DesktopNavTab.library ||
        DesktopNavTab.favorites ||
        DesktopNavTab.sharedPlaylist ||
        DesktopNavTab.album ||
        DesktopNavTab.collection =>
          FlowPlasmaTarget.library,
        DesktopNavTab.profile || DesktopNavTab.userProfile =>
          profileHasBanner
              ? FlowPlasmaTarget.hidden
              : FlowPlasmaTarget.profile,
        DesktopNavTab.account =>
          accountHasBanner
              ? FlowPlasmaTarget.hidden
              : FlowPlasmaTarget.profile,
        DesktopNavTab.artist => FlowPlasmaTarget.profile,
        DesktopNavTab.week ||
        DesktopNavTab.player =>
          FlowPlasmaTarget.hidden,
        DesktopNavTab.settings => FlowPlasmaTarget.settings,
        _ => FlowPlasmaTarget.ambient,
      };

  Widget _buildMainPane(
    BuildContext context, {
    required bool glass,
    bool lava = false,
  }) {
    final cs = Theme.of(context).colorScheme;
    final isLight = Theme.of(context).brightness == Brightness.light;
    final mainStack = Stack(
          children: [
              // Continuous GPU-morphing Flow Surface plasma shared across all tabs.
              // Smoothly glides, reshapes, and adapts intensity on every tab switch.
              if (!lava)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  height: 396,
                  child: IgnorePointer(
                    child: ValueListenableBuilder<Account?>(
                      valueListenable: Api.instance.account,
                      builder: (context, acc, _) {
                        final accHasBanner = acc?.bannerUrl != null &&
                            acc!.bannerUrl!.trim().isNotEmpty;
                        return ValueListenableBuilder<bool>(
                          valueListenable: desktopProfileHasBanner,
                          builder: (context, hasProfileBanner, _) =>
                              ValueListenableBuilder<double>(
                            valueListenable: _scrollProgress,
                            builder: (context, scrollP, _) =>
                                _NavSelector<DesktopNavTab>(
                              nav: _nav,
                              selector: (n) => n.tab,
                              builder: (context, activeTab, _) =>
                                  FlowSurfaceCanvas(
                                mode: FlowSurfaceMode.halftoneWave,
                                isLight: isLight,
                                plasmaTarget: _plasmaTargetForTab(
                                  activeTab,
                                  profileHasBanner: hasProfileBanner,
                                  accountHasBanner: accHasBanner,
                                ).withScroll(scrollP),
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  RepaintBoundary(
                    child: Material(
                      type: MaterialType.transparency,
                      child: ListenableBuilder(
                        listenable: _nav,
                        builder: (context, _) => _buildTopBar(
                          context,
                          glass: glass,
                          lava: lava,
                        ),
                      ),
                    ),
                  ),
                  Expanded(
                    child: NotificationListener<ScrollNotification>(
                      onNotification: (n) {
                        if (n.depth == 0 && n.metrics.axis == Axis.vertical) {
                          final p = (n.metrics.pixels / 240.0).clamp(0.0, 1.0);
                          if ((p - _scrollProgress.value).abs() > 0.015 ||
                              (p == 0.0 && _scrollProgress.value != 0.0)) {
                            _scrollProgress.value = p;
                          }
                        }
                        return false;
                      },
                      child: _NavSelector<
                          (
                            DesktopNavTab,
                            String,
                            String,
                            String,
                            String,
                            String,
                            String,
                            Object?,
                          )>(
                        nav: _nav,
                        selector: (n) => (
                          n.tab,
                          n.activePlaylistId ?? '',
                          n.activeUserHandle ?? '',
                          n.activeArtistName ?? '',
                          n.activeArtistSource ?? '',
                          n.activeSharedCode ?? '',
                          n.activeAlbumSeed == null
                              ? (n.activeCatalogAlbum?.id ?? '')
                              : '${n.activeCatalogAlbum?.id ?? ''}|${n.activeAlbumSeed!.source}:${n.activeAlbumSeed!.id}',
                          n.activeCollection,
                        ),
                        builder: (context, routeKey, _) => DesktopViewTransition(
                          viewKey: routeKey,
                          orderIndex: _routeOrderIndex(),
                          child: _buildCenterView(context),
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              Positioned(
                top: DesktopTokens.topBarHeight + 2,
                left: 0,
                right: 0,
                child: ListenableBuilder(
                  listenable: _suggestionsOverlayListenable,
                  builder: (context, _) {
                    final ov = _searchOverlay.value;
                    if (!ov.show ||
                        (ov.suggestions.isEmpty && ov.quickTracks.isEmpty)) {
                      return const SizedBox.shrink();
                    }
                    final inExpandedPlayer = _nav.tab == DesktopNavTab.player ||
                        _nav.fullscreenPlayer;
                    final showReveal = inExpandedPlayer
                        ? !_nav.playerNavOpen
                        : _nav.navHidden;
                    return Padding(
                      padding: EdgeInsets.only(
                        left: showReveal ? 72 : 22,
                        right: _nav.rightSideEnabled ? 118 : 72,
                      ),
                      child: TapRegion(
                        groupId: _searchTapGroup,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(
                            minWidth: 260,
                            maxHeight: 460,
                          ),
                          child: ValueListenableBuilder<Color?>(
                            valueListenable: DesktopTokens.activeBackdropColor,
                            builder: (context, _, _) => Material(
                              color: DesktopTokens.menuSurface(context),
                              surfaceTintColor: Colors.transparent,
                              elevation: 12,
                              shadowColor: Colors.black.withValues(alpha: 0.60),
                              shape: DesktopTokens.menuShape(context, radius: 20),
                              clipBehavior: Clip.antiAlias,
                              child: SingleChildScrollView(
                                padding: const EdgeInsets.all(6),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    for (final s in ov.suggestions)
                                      InkWell(
                                        borderRadius: BorderRadius.circular(12),
                                        onTap: () => _submitGlobalSearch(s),
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 10,
                                            vertical: 7,
                                          ),
                                          child: Row(
                                            children: [
                                              Container(
                                                width: 34,
                                                height: 34,
                                                decoration: BoxDecoration(
                                                  color: cs.onSurface
                                                      .withValues(alpha: 0.08),
                                                  shape: BoxShape.circle,
                                                ),
                                                alignment: Alignment.center,
                                                child: Icon(
                                                  Icons.search_rounded,
                                                  size: 17,
                                                  color: cs.onSurfaceVariant,
                                                ),
                                              ),
                                              const SizedBox(width: 12),
                                              Expanded(
                                                child:
                                                    _buildHighlightedSuggestion(
                                                  context,
                                                  s,
                                                  _searchCtrl.text.trim(),
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    if (ov.quickTracks.isNotEmpty) ...[
                                      if (ov.suggestions.isNotEmpty)
                                        Padding(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 10,
                                            vertical: 4,
                                          ),
                                          child: Divider(
                                            height: 1,
                                            thickness: 1,
                                            color: cs.outlineVariant.withValues(
                                              alpha: 0.20,
                                            ),
                                          ),
                                        ),
                                      for (final track in ov.quickTracks)
                                        _buildQuickTrackRow(
                                          context,
                                          track,
                                          ov.likedTrackKeys,
                                        ),
                                    ],
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          );
    if (lava) {
      return LavaGlassPane(
        borderRadius: DesktopTokens.panelRadius,
        isCenterStage: true,
        child: mainStack,
      );
    }
    return DecoratedBox(
      decoration: DesktopTokens.panelDecoration(
        context,
        color: DesktopTokens.mainSurface(context, glass: glass),
        glass: glass,
      ),
      child: ClipRect(child: mainStack),
    );
  }

  Widget _buildHighlightedSuggestion(
    BuildContext context,
    String text,
    String query,
  ) {
    final cs = Theme.of(context).colorScheme;
    final q = query.trim();
    final normalText = text.toLowerCase().replaceAll('ё', 'е');
    final normalQ = q.toLowerCase().replaceAll('ё', 'е');
    if (normalQ.isNotEmpty && normalText.startsWith(normalQ) && q.length <= text.length) {
      return Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: text.substring(0, q.length),
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
                color: cs.onSurface,
              ),
            ),
            TextSpan(
              text: text.substring(q.length),
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w400,
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      );
    }
    return Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        fontSize: 13.5,
        fontWeight: FontWeight.w500,
        color: cs.onSurface,
      ),
    );
  }

  bool _canLoadQuickArtUrl(String? url) {
    if (url == null || url.isEmpty || _isWidgetTest) return false;
    return url.startsWith('https://') ||
        url.startsWith('http://') ||
        url.startsWith('file://') ||
        url.startsWith('/avatars/');
  }

  static String _fmtQuickDuration(double sec) {
    if (!sec.isFinite || sec <= 0) return '';
    final total = sec.round();
    if (total <= 0) return '';
    return '${total ~/ 60}:${(total % 60).toString().padLeft(2, '0')}';
  }

  Widget _buildQuickTrackRow(
    BuildContext context,
    Track track,
    Set<String> likedTrackKeys,
  ) {
    final cs = Theme.of(context).colorScheme;
    final a = _safeAudio;
    final cur = a?.current;
    final isCurrent =
        cur != null && cur.source == track.source && cur.id == track.id;
    final isPlaying = isCurrent && (a?.player.playing ?? false);
    final durText = _fmtQuickDuration(track.durationSec);
    final liked = likedTrackKeys.contains('${track.source}:${track.id}');
    final hasArtist = track.artist.trim().isNotEmpty;

    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () => _playQuickTrack(track),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
        child: Row(
          children: [
            ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: SizedBox.square(
                dimension: 42,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (_canLoadQuickArtUrl(track.artwork))
                      artImage(track.artwork!, size: 42)
                    else
                      ColoredBox(
                        color: cs.surfaceContainerHigh,
                        child: Center(
                          child: Icon(
                            Icons.music_note_rounded,
                            size: 20,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ),
                    if (isCurrent)
                      ColoredBox(
                        color: Colors.black.withValues(alpha: 0.42),
                        child: Center(
                          child: Icon(
                            isPlaying
                                ? Icons.pause_rounded
                                : Icons.play_arrow_rounded,
                            size: 20,
                            color: Colors.white,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    track.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                      color: isCurrent ? cs.primary : cs.onSurface,
                    ),
                  ),
                  const SizedBox(height: 1),
                  Row(
                    children: [
                      Text(
                        hasArtist ? '${tr('Трек')} • ' : tr('Трек'),
                        style: TextStyle(
                          fontSize: 12,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      if (hasArtist)
                        Flexible(
                          child: Text(
                            track.artist,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
            if (durText.isNotEmpty) ...[
              const SizedBox(width: 8),
              Text(
                durText,
                style: TextStyle(
                  fontSize: 11.5,
                  color: cs.onSurfaceVariant.withValues(alpha: 0.80),
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
            const SizedBox(width: 4),
            IconButton(
              tooltip: liked ? tr('Убрать из любимого') : tr('В любимые'),
              visualDensity: VisualDensity.compact,
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 34, height: 34),
              onPressed: () => _toggleQuickTrackLike(track),
              icon: Icon(
                liked
                    ? Icons.check_circle_rounded
                    : Icons.add_circle_outline_rounded,
                size: 21,
                color: liked ? const Color(0xFF1ED760) : cs.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _searchPlaceholder() {
    if (_nav.tab == DesktopNavTab.library &&
        _nav.activePlaylistId == downloadsTileId) {
      return tr('Поиск по скачанным трекам');
    }
    if (_nav.tab == DesktopNavTab.library && _nav.activePlaylistId != null) {
      return tr('Поиск в плейлисте…');
    }
    if (_nav.tab == DesktopNavTab.favorites) {
      return tr('Поиск в избранном…');
    }
    if (_nav.tab == DesktopNavTab.history) {
      return tr('Поиск в истории…');
    }
    if (_nav.tab == DesktopNavTab.library) {
      return tr('Поиск в медиатеке…');
    }
    return tr('Трек, артист или ссылка');
  }

  String? _searchContextBadge() {
    if (_nav.tab == DesktopNavTab.library &&
        _nav.activePlaylistId == downloadsTileId) {
      return tr('Скачанное');
    }
    if (_nav.tab == DesktopNavTab.library && _nav.activePlaylistId != null) {
      return tr('Плейлист');
    }
    if (_nav.tab == DesktopNavTab.favorites) {
      return tr('Любимое');
    }
    if (_nav.tab == DesktopNavTab.history) {
      return tr('История');
    }
    if (_nav.tab == DesktopNavTab.library) {
      return tr('Медиатека');
    }
    return null;
  }

  Widget _buildTopBar(
    BuildContext context, {
    required bool glass,
    bool lava = false,
  }) {
    final cs = Theme.of(context).colorScheme;
    final ctxBadge = _searchContextBadge();
    final notifsActive = _nav.tab == DesktopNavTab.notifications;
    final inPlayer =
        _nav.tab == DesktopNavTab.player || _nav.fullscreenPlayer;
    final onHome = _nav.tab == DesktopNavTab.home && !inPlayer;
    final showSearchBar = _nav.tab == DesktopNavTab.search ||
        _nav.tab == DesktopNavTab.library ||
        _nav.tab == DesktopNavTab.favorites ||
        _nav.tab == DesktopNavTab.history;
    final showNavReveal =
        (!inPlayer && _nav.navHidden) || (inPlayer && !_nav.playerNavOpen);

    return SizedBox(
      height: showSearchBar ? DesktopTokens.topBarHeight : 54.0,
      child: Padding(
        padding: EdgeInsets.fromLTRB(22, showSearchBar ? 12 : 10, 22, showSearchBar ? 8 : 4),
        child: Row(
          children: [
            if (showNavReveal) ...[
              _TopBarIconButton(
                key: inPlayer
                    ? const ValueKey('desktop_player_nav_reveal')
                    : const ValueKey('desktop_nav_reveal'),
                tooltip: tr('Показать боковую панель'),
                iconBuilder: (fg) => Icon(
                  Icons.chevron_right_rounded,
                  color: fg,
                  size: 20,
                ),
                active: false,
                onPressed: () {
                  tick();
                  if (inPlayer) {
                    _nav.setPlayerNavOpen(true);
                  } else {
                    _nav.setNavHidden(false);
                  }
                },
              ),
              const SizedBox(width: 10),
            ],
            Expanded(
              child: !showSearchBar
                  ? const SizedBox.shrink(key: ValueKey('top_search_hidden'))
                  : TweenAnimationBuilder<double>(
                      key: const ValueKey('top_search_fade'),
                      tween: Tween<double>(
                        begin: isAnimationsOff ? 1.0 : 0.0,
                        end: 1.0,
                      ),
                      duration: isAnimationsOff
                          ? Duration.zero
                          : const Duration(milliseconds: 160),
                      curve: Curves.easeOutCubic,
                      builder: (context, opacity, child) =>
                          Opacity(opacity: opacity, child: child),
                      child: TapRegion(
                        key: const ValueKey('top_search_visible'),
                        groupId: _searchTapGroup,
                        child: ListenableBuilder(
                          listenable: _searchBoxListenable,
                          child: TextField(
                            controller: _searchCtrl,
                            focusNode: _searchFocus,
                            groupId: _searchTapGroup,
                            textInputAction: TextInputAction.search,
                            onChanged: _onSearchChanged,
                            onSubmitted: _submitGlobalSearch,
                            style: TextStyle(
                              fontSize: 14,
                              color: cs.onSurface,
                            ),
                            decoration: InputDecoration(
                              isDense: true,
                              border: InputBorder.none,
                              contentPadding: EdgeInsets.zero,
                              hintText: _searchPlaceholder(),
                              hintStyle: TextStyle(
                                fontSize: 14,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                          ),
                          builder: (context, searchField) {
                            final hasFocus = _searchFocus.hasFocus;
                            final hasText = _searchCtrl.text.isNotEmpty;
                            return AnimatedContainer(
                              duration: const Duration(milliseconds: 160),
                              width: double.infinity,
                              height: DesktopTokens.searchBarHeight,
                              decoration: BoxDecoration(
                                color: lava
                                    ? Colors.white.withValues(
                                        alpha: hasFocus ? 0.072 : 0.038,
                                      )
                                    : DesktopTokens.searchSurface(
                                        context,
                                        glass: glass,
                                        ambient: true,
                                      ),
                                borderRadius: BorderRadius.circular(999),
                                border: Border.all(
                                  color: lava
                                      ? Colors.white.withValues(
                                          alpha: hasFocus ? 0.18 : 0.065,
                                        )
                                      : (hasFocus
                                          ? cs.primary.withValues(alpha: 0.78)
                                          : (glass
                                              ? Colors.white
                                                  .withValues(alpha: 0.10)
                                              : cs.outlineVariant
                                                  .withValues(alpha: 0.18))),
                                  width: lava
                                      ? (hasFocus ? 1.0 : 0.85)
                                      : (hasFocus ? 1.5 : 1.0),
                                ),
                              ),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                              ),
                              child: Row(
                                children: [
                                  PolyMinimalIcon(
                                    PolyIconKind.search,
                                    size: 17,
                                    color: hasFocus
                                        ? cs.primary
                                        : cs.onSurfaceVariant,
                                    active: hasFocus,
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(child: searchField!),
                                  if (hasText)
                                    IconButton(
                                      tooltip: tr('Очистить'),
                                      visualDensity: VisualDensity.compact,
                                      padding: EdgeInsets.zero,
                                      constraints:
                                          const BoxConstraints.tightFor(
                                        width: 28,
                                        height: 28,
                                      ),
                                      icon: const Icon(
                                        Icons.close_rounded,
                                        size: 18,
                                      ),
                                      onPressed: _clearSearch,
                                    ),
                                  if (ctxBadge != null) ...[
                                    const SizedBox(width: 8),
                                    Container(
                                      height: 24,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 10,
                                      ),
                                      decoration: BoxDecoration(
                                        color: cs.primaryContainer
                                            .withValues(alpha: 0.65),
                                        borderRadius:
                                            BorderRadius.circular(999),
                                      ),
                                      alignment: Alignment.center,
                                      child: Text(
                                        ctxBadge,
                                        style: TextStyle(
                                          fontSize: 12,
                                          fontWeight: FontWeight.w600,
                                          color: cs.onPrimaryContainer,
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            );
                          },
                        ),
                      ),
              ),
            ),
            const SizedBox(width: 12),
            if (inPlayer) ...[
              _TopBarIconButton(
                tooltip: tr('Свернуть'),
                iconBuilder: (fg) => PolyMinimalIcon(
                  PolyIconKind.collapse,
                  size: 17,
                  color: fg,
                ),
                active: false,
                onPressed: () {
                  tick();
                  _nav.setFullscreenPlayer(false);
                },
              ),
              const SizedBox(width: 8),
            ],
            if (onHome) ...[
              _TopBarIconButton(
                key: const ValueKey('desktop_home_wave_settings_btn'),
                tooltip: tr('Настройка волны'),
                iconBuilder: (fg) => Icon(
                  Icons.more_horiz_rounded,
                  size: 20,
                  color: fg,
                ),
                active: false,
                onPressed: () {
                  tick();
                  unawaited(showDesktopWaveDialog(context));
                },
              ),
              const SizedBox(width: 8),
            ],
            ValueListenableBuilder<int>(
              valueListenable: unreadNotifications,
              builder: (context, n, _) => _TopBarIconButton(
                tooltip: tr('Уведомления'),
                iconBuilder: (fg) => PolyMinimalIcon(
                  PolyIconKind.bell,
                  size: 18,
                  color: fg,
                  active: n > 0 || notifsActive,
                ),
                active: notifsActive,
                badgeCount: n,
                onPressed: () => _selectTab(DesktopNavTab.notifications),
              ),
            ),
          ],
        ),
      ),
    );
  }

  int _routeOrderIndex() {
    switch (_nav.tab) {
      case DesktopNavTab.home:
        return 0;
      case DesktopNavTab.search:
        return 1;
      case DesktopNavTab.library:
        final pid = _nav.activePlaylistId;
        if (pid != null && pid.isNotEmpty) {
          final idx = _playlists.indexWhere((p) => p.id == pid);
          return 10 + (idx >= 0 ? idx : 0);
        }
        return 2;
      case DesktopNavTab.favorites:
        return 3;
      case DesktopNavTab.week:
        return 4;
      case DesktopNavTab.history:
        return 5;
      case DesktopNavTab.notifications:
        return 50;
      case DesktopNavTab.together:
        return 51;
      case DesktopNavTab.userProfile:
      case DesktopNavTab.artist:
      case DesktopNavTab.sharedPlaylist:
      case DesktopNavTab.album:
        return 60;
      case DesktopNavTab.collection:
        return 61;
      case DesktopNavTab.profile:
        return 70;
      case DesktopNavTab.account:
        return 71;
      case DesktopNavTab.settings:
        return 72;
      case DesktopNavTab.player:
        return 80;
    }
  }

  Widget _buildCenterView(BuildContext context) {
    return switch (_nav.tab) {
      DesktopNavTab.home => DesktopHomeView(nav: _nav),
      DesktopNavTab.search => DesktopSearchView(
          nav: _nav,
          submitSeq: _searchSubmitSeq,
          onClearSearch: _clearSearch,
        ),
      DesktopNavTab.library => DesktopLibraryView(
          nav: _nav,
          favoritesOnly: false,
          playlistId: _nav.activePlaylistId,
        ),
      DesktopNavTab.favorites => DesktopLibraryView(
          nav: _nav,
          favoritesOnly: true,
          playlistId: null,
        ),
      DesktopNavTab.week => DesktopWeekView(nav: _nav),
      DesktopNavTab.history => DesktopHistoryView(nav: _nav),
      DesktopNavTab.notifications => const DesktopNotificationsView(),
      DesktopNavTab.together => const _DesktopTogetherView(),
      DesktopNavTab.profile => DesktopProfileView(nav: _nav),
      DesktopNavTab.userProfile => DesktopProfileView(
          nav: _nav,
          handle: _nav.activeUserHandle,
        ),
      DesktopNavTab.account => DesktopAccountView(nav: _nav),
      DesktopNavTab.settings => DesktopSettingsView(nav: _nav),
      DesktopNavTab.player => DesktopPlayerView(nav: _nav),
      DesktopNavTab.artist => DesktopArtistView(
          nav: _nav,
          artistName: _nav.activeArtistName ?? '',
          source: _nav.activeArtistSource,
        ),
      DesktopNavTab.sharedPlaylist => DesktopSharedPlaylistView(
          nav: _nav,
          code: _nav.activeSharedCode ?? '',
        ),
      DesktopNavTab.album => (_nav.activeAlbumSeed != null ||
              _nav.activeCatalogAlbum != null)
          ? DesktopAlbumView(
              nav: _nav,
              seedTrack: _nav.activeAlbumSeed ??
                  _nav.activeCatalogAlbum!.toSyntheticSeedTrack(),
              catalogAlbum: _nav.activeCatalogAlbum,
            )
          : DesktopHomeView(nav: _nav),
      DesktopNavTab.collection => _nav.activeCollection is WaveCollection
          ? DesktopWaveCollectionView(
              nav: _nav,
              collection: _nav.activeCollection! as WaveCollection,
            )
          : DesktopHomeView(nav: _nav),
    };
  }
}

class _TopBarIconButton extends StatefulWidget {
  const _TopBarIconButton({
    super.key,
    required this.tooltip,
    this.icon,
    this.iconBuilder,
    required this.active,
    required this.onPressed,
    this.badgeCount = 0,
  }) : assert(icon != null || iconBuilder != null);

  final String tooltip;
  final IconData? icon;
  final Widget Function(Color fg)? iconBuilder;
  final bool active;
  final VoidCallback onPressed;
  final int badgeCount;

  @override
  State<_TopBarIconButton> createState() => _TopBarIconButtonState();
}

class _TopBarIconButtonState extends State<_TopBarIconButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bg = _hovered
        ? cs.onSurface.withValues(alpha: 0.09)
        : Colors.transparent;
    final fg = widget.active
        ? cs.primary
        : (_hovered ? cs.onSurface : cs.onSurfaceVariant);

    return Tooltip(
      message: widget.tooltip,
      child: DesktopTapScale(
        pressedScale: 0.92,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: SizedBox.square(
            dimension: 40,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Positioned.fill(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: bg,
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: Material(
                      type: MaterialType.transparency,
                      borderRadius: BorderRadius.circular(11),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: widget.onPressed,
                        borderRadius: BorderRadius.circular(11),
                        hoverColor: Colors.transparent,
                        splashColor: cs.primary.withValues(alpha: 0.14),
                        child: Center(
                          child: widget.iconBuilder != null
                              ? widget.iconBuilder!(fg)
                              : Icon(
                                  widget.icon,
                                  size: 21,
                                  color: fg,
                                ),
                        ),
                      ),
                    ),
                  ),
                ),
                if (widget.badgeCount > 0)
                  Positioned(
                    top: 3,
                    right: 3,
                    child: IgnorePointer(
                      child: Badge(
                        backgroundColor: cs.error,
                        textColor: cs.onError,
                        label: Text(
                          widget.badgeCount > 99 ? '99+' : '${widget.badgeCount}',
                          style: const TextStyle(
                            fontSize: 10,
                            fontWeight: FontWeight.w800,
                            height: 1.0,
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SidebarPlaylistEntry {
  const _SidebarPlaylistEntry.favorites({required this.trackCount})
      : id = _DesktopShellState._favoritesEntryId,
        playlist = null;

  _SidebarPlaylistEntry.playlist(PlaylistInfo p)
      : id = p.id,
        playlist = p,
        trackCount = null;

  final String id;
  final PlaylistInfo? playlist;
  final int? trackCount;

  bool get isFavorites => playlist == null;
}

class _FavoritesPlaylistRow extends StatelessWidget {
  const _FavoritesPlaylistRow({
    required this.itemKey,
    required this.compact,
    required this.active,
    required this.trackCount,
    required this.pinned,
    required this.onTap,
  });

  final GlobalKey itemKey;
  final bool compact;
  final bool active;
  final int trackCount;
  final bool pinned;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final fg = active
        ? cs.onSurface
        : cs.onSurfaceVariant.withValues(alpha: 0.80);
    final leading = DecoratedBox(
      decoration: BoxDecoration(
        color: cs.onSurface.withValues(alpha: active ? 0.14 : 0.08),
        borderRadius: BorderRadius.circular(5),
        border: Border.all(
          color: cs.onSurface.withValues(alpha: active ? 0.22 : 0.12),
          width: 1.0,
        ),
      ),
      child: SizedBox.square(
        dimension: 22,
        child: Center(
          child: Icon(
            Icons.favorite_rounded,
            size: 13,
            color: active ? cs.onSurface : cs.onSurface.withValues(alpha: 0.86),
          ),
        ),
      ),
    );

    final tile = InkWell(
      key: itemKey,
      borderRadius: BorderRadius.circular(9),
      splashFactory: NoSplash.splashFactory,
      highlightColor: Colors.transparent,
      hoverColor: active
          ? Colors.transparent
          : cs.onSurface.withValues(alpha: 0.055),
      onTap: onTap,
      child: SizedBox(
        height: 40,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: compact ? 0 : 12),
          child: compact
              ? Center(child: leading)
              : Row(
                  children: [
                    leading,
                    const SizedBox(width: 11),
                    Expanded(
                      child: Text(
                        tr('Любимое'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontFamily: 'Onest',
                          fontFamilyFallback: polyFontFallback,
                          fontSize: 13.5,
                          fontWeight:
                              active ? FontWeight.w700 : FontWeight.w600,
                          color: fg,
                        ),
                      ),
                    ),
                    if (pinned)
                      Padding(
                        padding: const EdgeInsets.only(left: 6),
                        child: Icon(
                          Icons.push_pin_rounded,
                          size: 12,
                          color: cs.onSurfaceVariant.withValues(alpha: 0.62),
                        ),
                      ),
                    if (trackCount > 0)
                      Padding(
                        padding: const EdgeInsets.only(left: 6),
                        child: Text(
                          '$trackCount',
                          style: TextStyle(
                            fontSize: 11.5,
                            fontWeight: FontWeight.w500,
                            fontFeatures: const [FontFeature.tabularFigures()],
                            color: cs.onSurfaceVariant.withValues(alpha: 0.56),
                          ),
                        ),
                      ),
                  ],
                ),
        ),
      ),
    );
    return compact ? Tooltip(message: tr('Любимое'), child: tile) : tile;
  }
}

class _PlaylistNavRow extends StatefulWidget {
  const _PlaylistNavRow({
    required this.itemKey,
    required this.playlist,
    required this.compact,
    required this.active,
    required this.pinned,
    required this.onTap,
    required this.onPlay,
    required this.onTogglePin,
    required this.onRename,
    required this.onShare,
    required this.onDelete,
  });

  final GlobalKey itemKey;
  final PlaylistInfo playlist;
  final bool compact;
  final bool active;
  final bool pinned;
  final VoidCallback onTap;
  final VoidCallback onPlay;
  final VoidCallback onTogglePin;
  final VoidCallback onRename;
  final VoidCallback onShare;
  final VoidCallback onDelete;

  @override
  State<_PlaylistNavRow> createState() => _PlaylistNavRowState();
}

class _PlaylistNavRowState extends State<_PlaylistNavRow> {
  bool _hovered = false;
  bool _menuOpen = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final p = widget.playlist;
    final active = widget.active;
    final fg = active
        ? cs.onSurface
        : cs.onSurfaceVariant.withValues(alpha: 0.80);
    final art = TileOrder.instance.playlistCover(p.id) ??
        (p.tracks.isNotEmpty ? p.tracks.first.artwork : null);

    final leading = ClipRRect(
      borderRadius: BorderRadius.circular(5),
      child: SizedBox.square(
        dimension: 22,
        child: art != null && art.isNotEmpty
            ? artImage(art, size: 22)
            : DecoratedBox(
                decoration: BoxDecoration(
                  color: active
                      ? cs.onSurface.withValues(alpha: 0.14)
                      : cs.surfaceContainerHighest,
                ),
                child: Icon(
                  Icons.queue_music_rounded,
                  size: 14,
                  color: fg,
                ),
              ),
      ),
    );

    final tile = MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: InkWell(
        key: widget.itemKey,
        borderRadius: BorderRadius.circular(9),
        splashFactory: NoSplash.splashFactory,
        highlightColor: Colors.transparent,
        hoverColor: active
            ? Colors.transparent
            : cs.onSurface.withValues(alpha: 0.055),
        onTap: widget.onTap,
        child: SizedBox(
          height: 40,
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: widget.compact ? 0 : 12,
            ),
            child: widget.compact
                ? Center(child: leading)
                : Row(
                    children: [
                      leading,
                      const SizedBox(width: 11),
                      Expanded(
                        child: Text(
                          p.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: 'Onest',
                            fontFamilyFallback: polyFontFallback,
                            fontSize: 13.5,
                            fontWeight:
                                active ? FontWeight.w700 : FontWeight.w600,
                            color: fg,
                          ),
                        ),
                      ),
                      if (_hovered || _menuOpen)
                        PopupMenuButton<String>(
                          tooltip: tr('Ещё'),
                          padding: EdgeInsets.zero,
                          shape: DesktopTokens.menuShape(context, radius: 14),
                          color: DesktopTokens.menuSurface(context),
                          surfaceTintColor: Colors.transparent,
                          elevation: 12,
                          shadowColor: Colors.black.withValues(alpha: 0.60),
                          onOpened: () {
                            if (mounted) setState(() => _menuOpen = true);
                          },
                          onCanceled: () {
                            if (mounted) setState(() => _menuOpen = false);
                          },
                          onSelected: (act) {
                            if (mounted) setState(() => _menuOpen = false);
                            switch (act) {
                              case 'play':
                                widget.onPlay();
                              case 'pin':
                                widget.onTogglePin();
                              case 'rename':
                                widget.onRename();
                              case 'share':
                                widget.onShare();
                              case 'delete':
                                widget.onDelete();
                            }
                          },
                          itemBuilder: (ctx) => [
                            PopupMenuItem<String>(
                              value: 'play',
                              child: Row(
                                children: [
                                  const Icon(Icons.play_arrow_rounded, size: 18),
                                  const SizedBox(width: 10),
                                  Text(tr('Слушать')),
                                ],
                              ),
                            ),
                            PopupMenuItem<String>(
                              value: 'pin',
                              child: Row(
                                children: [
                                  Icon(
                                    widget.pinned
                                        ? Icons.push_pin_rounded
                                        : Icons.push_pin_outlined,
                                    size: 17,
                                  ),
                                  const SizedBox(width: 10),
                                  Text(
                                    widget.pinned
                                        ? tr('Открепить')
                                        : tr('Закрепить'),
                                  ),
                                ],
                              ),
                            ),
                            PopupMenuItem<String>(
                              value: 'rename',
                              child: Row(
                                children: [
                                  const Icon(Icons.edit_outlined, size: 18),
                                  const SizedBox(width: 10),
                                  Text(tr('Переименовать')),
                                ],
                              ),
                            ),
                            PopupMenuItem<String>(
                              value: 'share',
                              child: Row(
                                children: [
                                  const Icon(Icons.share_rounded, size: 18),
                                  const SizedBox(width: 10),
                                  Text(tr('Поделиться')),
                                ],
                              ),
                            ),
                            const PopupMenuDivider(),
                            PopupMenuItem<String>(
                              value: 'delete',
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.delete_outline_rounded,
                                    size: 18,
                                    color: cs.error,
                                  ),
                                  const SizedBox(width: 10),
                                  Text(
                                    tr('Удалить'),
                                    style: TextStyle(color: cs.error),
                                  ),
                                ],
                              ),
                            ),
                          ],
                          child: SizedBox.square(
                            dimension: 24,
                            child: Center(
                              child: Icon(
                                Icons.more_horiz_rounded,
                                size: 17,
                                color: fg,
                              ),
                            ),
                          ),
                        )
                      else ...[
                        if (widget.pinned)
                          Padding(
                            padding: const EdgeInsets.only(left: 6),
                            child: Icon(
                              Icons.push_pin_rounded,
                              size: 12,
                              color:
                                  cs.onSurfaceVariant.withValues(alpha: 0.62),
                            ),
                          ),
                        if (p.tracks.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.only(left: 6),
                            child: Text(
                              '${p.tracks.length}',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w500,
                                fontFeatures: const [
                                  FontFeature.tabularFigures(),
                                ],
                                color:
                                    cs.onSurfaceVariant.withValues(alpha: 0.56),
                              ),
                            ),
                          ),
                      ],
                    ],
                  ),
          ),
        ),
      ),
    );
    return widget.compact ? Tooltip(message: p.name, child: tile) : tile;
  }
}

/// Inline desktop «Слушать вместе» lobby, chat, queue & friend invite view.
class _DesktopTogetherView extends StatefulWidget {
  const _DesktopTogetherView({this.inDialog = false});

  final bool inDialog;

  @override
  State<_DesktopTogetherView> createState() => _DesktopTogetherViewState();
}

class _DesktopTogetherViewState extends State<_DesktopTogetherView> {
  int _tab = 0;
  bool _busy = false;
  final Set<String> _invited = <String>{};
  late final Future<List<ProfileUser>> _friends = _safeFriends();
  final TextEditingController _chatCtrl = TextEditingController();
  final ScrollController _chatScroll = ScrollController();
  final TextEditingController _searchCtrl = TextEditingController();
  Timer? _searchDebounce;
  bool _searching = false;
  List<Track>? _searchResults;
  late final Future<List<Track>> _likesFuture = _safeFavorites();
  final Set<String> _addedKeys = <String>{};
  bool _sendingChat = false;
  int _lastMsgId = 0;

  static Future<List<ProfileUser>> _safeFriends() async {
    try {
      return (await loadFriends()).friends;
    } catch (_) {
      return const <ProfileUser>[];
    }
  }

  static Future<List<Track>> _safeFavorites() async {
    try {
      return await favorites();
    } catch (_) {
      return const <Track>[];
    }
  }

  @override
  void initState() {
    super.initState();
    Together.instance.setChatVisible(false);
  }

  @override
  void dispose() {
    Together.instance.setChatVisible(false);
    _searchDebounce?.cancel();
    _chatCtrl.dispose();
    _chatScroll.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() fn) async {
    setState(() => _busy = true);
    try {
      await fn();
    } on ApiException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message)));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Не получилось — проверь интернет'))),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _selectTab(int idx) {
    tick();
    setState(() => _tab = idx);
    Together.instance.setChatVisible(idx == 1);
  }

  Future<void> _confirmLeave(Together tg) async {
    final isLast = tg.memberCount <= 1;
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Выйти из комнаты?'),
      message: isLast
          ? tr('Ты последний участник — после выхода комната закроется.')
          : tr('Ты отключишься, но комната останется открытой для остальных.'),
    )) {
      return;
    }
    if (!mounted || _busy) return;
    await _run(tg.leave);
  }

  Future<void> _submitChat() async {
    final text = _chatCtrl.text.trim();
    if (text.isEmpty || _sendingChat) return;
    setState(() => _sendingChat = true);
    try {
      await Together.instance.sendChat(text);
      if (!mounted) return;
      _chatCtrl.clear();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _chatScroll.hasClients) {
          _chatScroll.animateTo(
            _chatScroll.position.maxScrollExtent,
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
          );
        }
      });
    } on ApiException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message)));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Не получилось отправить сообщение'))),
        );
      }
    } finally {
      if (mounted) setState(() => _sendingChat = false);
    }
  }

  void _onSearchChanged(String raw) {
    _searchDebounce?.cancel();
    final q = raw.trim();
    if (q.isEmpty) {
      setState(() {
        _searching = false;
        _searchResults = null;
      });
      return;
    }
    setState(() => _searching = true);
    _searchDebounce = Timer(const Duration(milliseconds: 300), () async {
      try {
        final found = await searchIn(query: q, source: 'all');
        if (!mounted || _searchCtrl.text.trim() != q) return;
        setState(() {
          _searching = false;
          _searchResults = found;
        });
      } catch (_) {
        if (!mounted || _searchCtrl.text.trim() != q) return;
        setState(() {
          _searching = false;
          _searchResults = const [];
        });
      }
    });
  }

  Future<void> _addTrackToRoom(Track t, String position) async {
    tick();
    final markKey = '${t.source}:${t.id}:$position';
    try {
      await Together.instance.addTracks([t], position: position);
      if (!mounted) return;
      setState(() => _addedKeys.add(markKey));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          duration: const Duration(milliseconds: 1400),
          content: Text(
            position == 'after_next'
                ? tr('Добавлено после следующего трека')
                : tr('Добавлено в конец очереди'),
          ),
        ),
      );
    } on ApiException catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(e.message)));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Не получилось — проверь интернет'))),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final tg = Together.instance;

    return ValueListenableBuilder<String>(
      valueListenable: appLang,
      builder: (context, _, _) => ValueListenableBuilder<Map<String, dynamic>?>(
        valueListenable: tg.room,
        builder: (context, room, _) {
          final cs = Theme.of(context).colorScheme;
          final t = Theme.of(context);

          if (room == null) {
            final lobbyHero = TogetherLobbyHero(
              busy: _busy,
              inDialog: widget.inDialog,
              onCreate: () => _run(tg.create),
              onJoinCode: (code) => _run(() => tg.join(code)),
              onClose:
                  widget.inDialog ? () => Navigator.of(context).pop() : null,
            );
            if (widget.inDialog) {
              return SingleChildScrollView(child: lobbyHero);
            }
            return Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 500),
                  child: DesktopCascadeItem(
                    index: 0,
                    child: lobbyHero,
                  ),
                ),
              ),
            );
          }

          final memberCount =
              (room['members'] as List? ?? const []).whereType<Map>().length;

          return Padding(
            padding: widget.inDialog
                ? const EdgeInsets.fromLTRB(24, 20, 24, 18)
                : const EdgeInsets.fromLTRB(22, 8, 22, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        tr('Слушать вместе'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: (widget.inDialog
                                ? t.textTheme.titleLarge
                                : t.textTheme.headlineMedium)
                            ?.copyWith(fontWeight: FontWeight.w800),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: ShapeDecoration(
                        color: cs.primary.withValues(alpha: 0.14),
                        shape: const StadiumBorder(),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Container(
                            width: 7,
                            height: 7,
                            decoration: BoxDecoration(
                              color: cs.primary,
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            '$memberCount',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w800,
                              color: cs.primary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Spacer(),
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: cs.onSurface,
                        side: BorderSide(
                          color: cs.primary.withValues(alpha: 0.28),
                        ),
                      ),
                      onPressed: _busy ? null : () => _confirmLeave(tg),
                      icon: Icon(
                        Icons.logout_rounded,
                        size: 18,
                        color: cs.primary,
                      ),
                      label: Text(tr('Выйти из комнаты')),
                    ),
                    if (widget.inDialog) ...[
                      const SizedBox(width: 8),
                      IconButton(
                        tooltip: tr('Закрыть'),
                        onPressed: () => Navigator.of(context).pop(),
                        style: IconButton.styleFrom(
                          backgroundColor: cs.surfaceContainerHigh,
                        ),
                        icon: Icon(
                          Icons.close_rounded,
                          size: 19,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerLeft,
                  child: ValueListenableBuilder<int>(
                    valueListenable: tg.unreadChat,
                    builder: (_, unread, _) {
                      final flow = isFlowSurfacePreset();
                      final items = [
                        (Icons.queue_music_rounded, tr('Очередь')),
                        (
                          Icons.chat_bubble_outline_rounded,
                          unread > 0 ? '${tr('Чат')} ($unread)' : tr('Чат'),
                        ),
                        (Icons.add_rounded, tr('+ Трек')),
                      ];
                      final lineColor = flow
                          ? cs.onSurface.withValues(alpha: 0.10)
                          : cs.outlineVariant.withValues(alpha: 0.25);
                      return Container(
                        decoration: BoxDecoration(
                          border: Border(
                            bottom: BorderSide(color: lineColor, width: 1),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (var i = 0; i < items.length; i++)
                              InkWell(
                                onTap: () => _selectTab(i),
                                borderRadius: const BorderRadius.vertical(
                                  top: Radius.circular(6),
                                ),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 10,
                                  ),
                                  decoration: BoxDecoration(
                                    border: Border(
                                      bottom: BorderSide(
                                        color: _tab == i
                                            ? cs.onSurface
                                            : Colors.transparent,
                                        width: 2,
                                      ),
                                    ),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        items[i].$1,
                                        size: 16,
                                        color: _tab == i
                                            ? cs.onSurface
                                            : cs.onSurfaceVariant,
                                      ),
                                      const SizedBox(width: 6),
                                      Text(
                                        items[i].$2,
                                        style: TextStyle(
                                          fontSize: 13.5,
                                          fontWeight: _tab == i
                                              ? FontWeight.w700
                                              : FontWeight.w500,
                                          color: _tab == i
                                              ? cs.onSurface
                                              : cs.onSurfaceVariant,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 12),
                Expanded(
                  child: switch (_tab) {
                    1 => _buildChat(context, room),
                    2 => _buildAddTrack(context),
                    _ => _buildQueueAndMembers(context, room),
                  },
                ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _buildQueueAndMembers(
    BuildContext context,
    Map<String, dynamic> room,
  ) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context);
    final tg = Together.instance;
    final members = [
      for (final m in (room['members'] as List? ?? const []))
        if (m is Map) m,
    ];
    final rawQueue = [
      for (final q in (room['queue'] as List? ?? const []))
        if (q is Map) q,
    ];
    final curIdx = rawQueue.isEmpty
        ? 0
        : ((room['index'] as num?)?.toInt() ?? 0).clamp(0, rawQueue.length - 1);

    return ListView(
      children: [
        Text(
          tr('Сейчас в комнате'),
          style: t.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
        ),
        const SizedBox(height: 10),
        Wrap(
          spacing: 12,
          runSpacing: 8,
          children: [
            for (final m in members)
              Chip(
                backgroundColor: cs.surfaceContainerHigh,
                side: BorderSide(color: cs.primary.withValues(alpha: 0.20)),
                avatar: CircleAvatar(
                  backgroundColor: cs.primaryContainer,
                  child: Text(
                    (() {
                      final raw = ((m['name'] as String?) ?? '').trim();
                      return raw.isNotEmpty
                          ? raw.characters.first.toUpperCase()
                          : '?';
                    })(),
                    style: TextStyle(
                      color: cs.onPrimaryContainer,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                label: Text(
                  m['name'] as String? ?? '',
                  style: TextStyle(color: cs.onSurface),
                ),
              ),
          ],
        ),
        const SizedBox(height: 16),
        Text(
          tr('Позвать друзей'),
          style: t.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
        ),
        const SizedBox(height: 6),
        FutureBuilder<List<ProfileUser>>(
          future: _friends,
          builder: (context, snap) {
            final inRoomIds = {
              for (final m in members)
                if (m['id'] != null) m['id'],
            };
            final list = [
              for (final u in snap.data ?? const <ProfileUser>[])
                if (u.handle.isNotEmpty && !inRoomIds.contains(u.id)) u,
            ];
            if (snap.connectionState != ConnectionState.done) {
              return const Padding(
                padding: EdgeInsets.all(12),
                child: PolyLiquidLoader(),
              );
            }
            if (list.isEmpty) {
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 6),
                child: Text(
                  tr('Некого звать — добавь друзей в профиле'),
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
              );
            }
            return Column(
              children: [
                for (final u in list.take(8))
                  Container(
                    margin: const EdgeInsets.only(bottom: 6),
                    decoration: BoxDecoration(
                      color: cs.surfaceContainer,
                      borderRadius: BorderRadius.circular(16),
                      border: Border.all(
                        color: cs.outlineVariant.withValues(alpha: 0.28),
                      ),
                    ),
                    child: ListTile(
                      tileColor: Colors.transparent,
                      dense: true,
                      leading: CircleAvatar(
                        radius: 17,
                        backgroundColor: cs.primaryContainer,
                        child: Text(
                          (u.name.isEmpty ? '?' : u.name.characters.first)
                              .toUpperCase(),
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: cs.onPrimaryContainer,
                          ),
                        ),
                      ),
                      title: Text(u.name),
                      trailing: _invited.contains(u.handle)
                          ? Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 5,
                              ),
                              decoration: ShapeDecoration(
                                color: cs.primary.withValues(alpha: 0.14),
                                shape: const StadiumBorder(),
                              ),
                              child: Text(
                                tr('Позван'),
                                style: TextStyle(
                                  color: cs.primary,
                                  fontWeight: FontWeight.w700,
                                  fontSize: 12,
                                ),
                              ),
                            )
                          : FilledButton.tonal(
                              onPressed: _busy
                                  ? null
                                  : () => _run(() async {
                                        await tg.invite(u.handle);
                                        _invited.add(u.handle);
                                      }),
                              child: Text(tr('Позвать')),
                            ),
                    ),
                  ),
              ],
            );
          },
        ),
        const SizedBox(height: 16),
        Row(
          children: [
            Expanded(
              child: Text(
                tr('Очередь комнаты'),
                style: t.textTheme.titleMedium
                    ?.copyWith(fontWeight: FontWeight.w800),
              ),
            ),
            TextButton.icon(
              onPressed: () => _selectTab(2),
              icon: const Icon(Icons.add_rounded, size: 18),
              label: Text(tr('Добавить трек')),
            ),
          ],
        ),
        const SizedBox(height: 6),
        if (rawQueue.isEmpty)
          Container(
            padding: const EdgeInsets.all(20),
            decoration: BoxDecoration(
              color: cs.surfaceContainer,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: cs.outlineVariant.withValues(alpha: 0.28),
              ),
            ),
            child: Column(
              children: [
                Icon(
                  Icons.queue_music_rounded,
                  size: 32,
                  color: cs.primary,
                ),
                const SizedBox(height: 8),
                Text(
                  tr('Очередь пока пуста — добавь первый трек для всех'),
                  textAlign: TextAlign.center,
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
                const SizedBox(height: 12),
                FilledButton.tonalIcon(
                  onPressed: () => _selectTab(2),
                  icon: const Icon(Icons.search_rounded, size: 18),
                  label: Text(tr('Найти трек')),
                ),
              ],
            ),
          )
        else
          for (var qi = curIdx; qi < math.min(rawQueue.length, curIdx + 40); qi++)
            Builder(builder: (_) {
              final item = rawQueue[qi];
              final isCurrent = qi == curIdx;
              final art = sanitizeRemoteArtUrl(item['artwork'] as String?);
              final flow = isFlowSurfacePreset();
              final itemBg = flow
                  ? (isCurrent
                      ? cs.onSurface.withValues(alpha: 0.08)
                      : Colors.transparent)
                  : (isCurrent ? cs.secondaryContainer : cs.surfaceContainer);
              final itemFg = flow
                  ? cs.onSurface
                  : (isCurrent ? cs.onSecondaryContainer : cs.onSurface);
              final itemSubFg = flow
                  ? cs.onSurfaceVariant
                  : (isCurrent
                      ? cs.onSecondaryContainer.withValues(alpha: 0.80)
                      : cs.onSurfaceVariant);
              return Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Material(
                  color: itemBg,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(flow ? 10 : 16),
                    side: flow
                        ? BorderSide(
                            color: cs.onSurface.withValues(
                              alpha: isCurrent ? 0.18 : 0.08,
                            ),
                          )
                        : (isCurrent
                            ? BorderSide(color: cs.primary.withValues(alpha: 0.30))
                            : BorderSide.none),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: ListTile(
                    tileColor: Colors.transparent,
                    onTap: () {
                      tick();
                      tg.local('jump', index: qi);
                    },
                    leading: ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: SizedBox.square(
                        dimension: 42,
                        child: art == null || art.isEmpty
                            ? ColoredBox(
                                color: cs.surfaceContainerHigh,
                                child: const Icon(Icons.music_note_rounded),
                              )
                            : artImage(art, size: 42),
                      ),
                    ),
                    title: Text(
                      item['title'] as String? ?? '',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight:
                            isCurrent ? FontWeight.w700 : FontWeight.w500,
                        color: itemFg,
                      ),
                    ),
                    subtitle: Text(
                      item['artist'] as String? ?? '',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: itemSubFg,
                      ),
                    ),
                    trailing: isCurrent
                        ? Icon(
                            Icons.graphic_eq_rounded,
                            color: flow ? cs.onSurface : cs.primary,
                          )
                        : null,
                  ),
                ),
              );
            }),
      ],
    );
  }

  Widget _buildChat(BuildContext context, Map<String, dynamic> room) {
    final cs = Theme.of(context).colorScheme;
    final msgs = Together.instance.messagesOf(room);
    final myId = Api.instance.account.value?.id ?? 0;
    if (msgs.isNotEmpty && msgs.last.id != _lastMsgId) {
      _lastMsgId = msgs.last.id;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_chatScroll.hasClients) {
          _chatScroll.jumpTo(_chatScroll.position.maxScrollExtent);
        }
      });
    }
    return Column(
      children: [
        Expanded(
          child: msgs.isEmpty
              ? Center(
                  child: Text(
                    tr('Напиши в чат — сообщение увидят все в комнате'),
                    style: TextStyle(color: cs.onSurfaceVariant),
                  ),
                )
              : ListView.builder(
                  controller: _chatScroll,
                  itemCount: msgs.length,
                  itemBuilder: (_, i) {
                    final m = msgs[i];
                    final mine = myId > 0 && m.userId == myId;
                    final flow = isFlowSurfacePreset();
                    final bubbleBg = flow
                        ? (mine
                            ? cs.onSurface
                            : DesktopTokens.cardSurface(context))
                        : (mine ? cs.primaryContainer : cs.surfaceContainerHigh);
                    final bubbleFg = flow
                        ? (mine ? cs.surface : cs.onSurface)
                        : (mine ? cs.onPrimaryContainer : cs.onSurface);
                    final bubbleMetaFg = flow
                        ? (mine
                            ? cs.surface.withValues(alpha: 0.72)
                            : cs.onSurfaceVariant)
                        : (mine
                            ? cs.onPrimaryContainer.withValues(alpha: 0.80)
                            : cs.primary);
                    return Align(
                      alignment:
                          mine ? Alignment.centerRight : Alignment.centerLeft,
                      child: Container(
                        margin: const EdgeInsets.only(bottom: 8),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        decoration: BoxDecoration(
                          color: bubbleBg,
                          borderRadius: BorderRadius.circular(flow ? 12 : 18),
                          border: flow
                              ? Border.all(
                                  color: cs.onSurface.withValues(alpha: 0.10),
                                )
                              : (mine
                                  ? Border.all(
                                      color: cs.primary.withValues(alpha: 0.25),
                                    )
                                  : null),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              '${mine ? tr('Ты') : m.name} · ${relTime(m.createdAt)}',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontWeight: FontWeight.w700,
                                color: bubbleMetaFg,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              m.text,
                              style: TextStyle(
                                color: bubbleFg,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
        ),
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _chatCtrl,
                onSubmitted: (_) => _submitChat(),
                decoration: InputDecoration(
                  hintText: tr('Сообщение в комнату…'),
                  filled: true,
                  fillColor: cs.surfaceContainerHigh,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(22),
                    borderSide: BorderSide.none,
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(22),
                    borderSide: BorderSide(
                      color: cs.outlineVariant.withValues(alpha: 0.30),
                    ),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(22),
                    borderSide: BorderSide(color: cs.primary, width: 1.4),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            IconButton.filled(
              onPressed: _sendingChat ? null : _submitChat,
              icon: const Icon(Icons.send_rounded),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildAddTrack(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    Widget buildList(List<Track> tracks) {
      if (tracks.isEmpty) {
        return Center(
          child: Text(
            tr('Ничего не найдено'),
            style: TextStyle(color: cs.onSurfaceVariant),
          ),
        );
      }
      return ListView.builder(
        itemCount: tracks.length,
        itemBuilder: (_, idx) {
          final trk = tracks[idx];
          final key = '${trk.source}:${trk.id}';
          final nextAdded = _addedKeys.contains('$key:after_next');
          final endAdded = _addedKeys.contains('$key:end');
          return ListTile(
            tileColor: Colors.transparent,
            leading: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: SizedBox.square(
                dimension: 42,
                child: trk.artwork == null
                    ? ColoredBox(
                        color: cs.surfaceContainerHigh,
                        child: const Icon(Icons.music_note_rounded),
                      )
                    : artImage(trk.artwork!, size: 42),
              ),
            ),
            title: Text(trk.title, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle:
                Text(trk.artist, maxLines: 1, overflow: TextOverflow.ellipsis),
            trailing: Wrap(
              spacing: 6,
              children: [
                FilledButton.tonalIcon(
                  onPressed: () => _addTrackToRoom(trk, 'after_next'),
                  icon: Icon(
                    nextAdded ? Icons.check_rounded : Icons.playlist_play_rounded,
                    size: 17,
                  ),
                  label: Text(tr('После след.')),
                ),
                OutlinedButton.icon(
                  onPressed: () => _addTrackToRoom(trk, 'end'),
                  icon: Icon(
                    endAdded ? Icons.check_rounded : Icons.add_to_queue_rounded,
                    size: 16,
                  ),
                  label: Text(tr('В конец')),
                ),
              ],
            ),
          );
        },
      );
    }

    return Column(
      children: [
        TextField(
          controller: _searchCtrl,
          onChanged: _onSearchChanged,
          decoration: InputDecoration(
            hintText: tr('Найти трек для общей очереди…'),
            prefixIcon: const Icon(Icons.search_rounded),
            filled: true,
            fillColor: cs.surfaceContainerHigh,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(20),
              borderSide: BorderSide.none,
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(20),
              borderSide: BorderSide(
                color: cs.outlineVariant.withValues(alpha: 0.30),
              ),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(20),
              borderSide: BorderSide(color: cs.primary, width: 1.4),
            ),
          ),
        ),
        const SizedBox(height: 10),
        Expanded(
          child: _searching
              ? const Center(child: PolyLiquidLoader())
              : _searchResults != null
                  ? buildList(_searchResults!)
                  : FutureBuilder<List<Track>>(
                      future: _likesFuture,
                      builder: (context, snap) => buildList(
                        (snap.data ?? const <Track>[])
                            .where((t) => t.source != 'local')
                            .take(25)
                            .toList(),
                      ),
                    ),
        ),
      ],
    );
  }
}

class _SearchOverlayData {
  const _SearchOverlayData({
    this.show = false,
    this.suggestions = const <String>[],
    this.quickTracks = const <Track>[],
    this.likedTrackKeys = const <String>{},
  });

  final bool show;
  final List<String> suggestions;
  final List<Track> quickTracks;
  final Set<String> likedTrackKeys;

  _SearchOverlayData copyWith({
    bool? show,
    List<String>? suggestions,
    List<Track>? quickTracks,
    Set<String>? likedTrackKeys,
  }) => _SearchOverlayData(
    show: show ?? this.show,
    suggestions: suggestions ?? this.suggestions,
    quickTracks: quickTracks ?? this.quickTracks,
    likedTrackKeys: likedTrackKeys ?? this.likedTrackKeys,
  );
}

class _NavSelector<T> extends StatefulWidget {
  const _NavSelector({
    required this.nav,
    required this.selector,
    required this.builder,
    this.child,
  });

  final DesktopNavController nav;
  final T Function(DesktopNavController nav) selector;
  final Widget Function(BuildContext context, T value, Widget? child) builder;
  final Widget? child;

  @override
  State<_NavSelector<T>> createState() => _NavSelectorState<T>();
}

class _NavSelectorState<T> extends State<_NavSelector<T>> {
  late T _value;

  @override
  void initState() {
    super.initState();
    _value = widget.selector(widget.nav);
    widget.nav.addListener(_onChanged);
  }

  @override
  void didUpdateWidget(covariant _NavSelector<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.nav != widget.nav) {
      oldWidget.nav.removeListener(_onChanged);
      widget.nav.addListener(_onChanged);
    }
    _value = widget.selector(widget.nav);
  }

  @override
  void dispose() {
    widget.nav.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (!mounted) return;
    final next = widget.selector(widget.nav);
    if (next != _value) {
      setState(() => _value = next);
    }
  }

  @override
  Widget build(BuildContext context) =>
      widget.builder(context, _value, widget.child);
}

/// Interactive horizontal column-width resizer placed seamlessly inside the
/// `DesktopTokens.shellGap` gutter between desktop shell panes.
class _DesktopColumnResizer extends StatefulWidget {
  const _DesktopColumnResizer({
    super.key,
    required this.width,
    required this.onDragDelta,
    this.onDragStart,
    this.onDragEnd,
    this.onDoubleTap,
  });

  final double width;
  final ValueChanged<double> onDragDelta;
  final VoidCallback? onDragStart;
  final VoidCallback? onDragEnd;
  final VoidCallback? onDoubleTap;

  @override
  State<_DesktopColumnResizer> createState() => _DesktopColumnResizerState();
}

class _DesktopColumnResizerState extends State<_DesktopColumnResizer> {
  bool _hovered = false;
  bool _dragging = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final active = _hovered || _dragging;
    final animOff = isAnimationsOff ||
        MediaQuery.disableAnimationsOf(context) ||
        !TickerMode.valuesOf(context).enabled;
    final pillColor = _dragging
        ? cs.primary
        : (_hovered
            ? cs.outlineVariant.withValues(alpha: 0.92)
            : Colors.transparent);
    final pillHeight = _dragging ? 64.0 : 44.0;

    return MouseRegion(
      cursor: SystemMouseCursors.resizeColumn,
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        dragStartBehavior: DragStartBehavior.down,
        onHorizontalDragStart: (_) {
          if (!_dragging) {
            setState(() => _dragging = true);
          }
          widget.onDragStart?.call();
        },
        onHorizontalDragUpdate: (details) {
          if (!_dragging) return;
          widget.onDragDelta(details.delta.dx);
        },
        onHorizontalDragEnd: (_) {
          if (!_dragging) return;
          setState(() => _dragging = false);
          widget.onDragEnd?.call();
        },
        onHorizontalDragCancel: () {
          if (!_dragging) return;
          setState(() => _dragging = false);
          widget.onDragEnd?.call();
        },
        onDoubleTap: widget.onDoubleTap,
        child: SizedBox(
          width: widget.width,
          child: Stack(
            alignment: Alignment.center,
            children: [
              // Permanent crisp 1px architectural hairline between flush panes
              Container(
                width: 1.0,
                color: cs.onSurface.withValues(alpha: 0.085),
              ),
              AnimatedContainer(
                duration: animOff
                    ? Duration.zero
                    : const Duration(milliseconds: 140),
                curve: Curves.easeOutCubic,
                width: 3.0,
                height: pillHeight,
                decoration: BoxDecoration(
                  color: active ? pillColor : Colors.transparent,
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Signature 3-dot chromatic spectrum indicator on «Моя неделя» in the sidebar.
class _ChromaticDotsBadge extends StatelessWidget {
  const _ChromaticDotsBadge();

  static const _colors = <Color>[
    Color(0xFF00C8FF),
    Color(0xFFFFD500),
    Color(0xFFFF3300),
  ];

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < _colors.length; i++) ...[
          if (i > 0) const SizedBox(width: 4),
          Container(
            width: 5,
            height: 5,
            decoration: BoxDecoration(
              color: _colors[i],
              shape: BoxShape.circle,
              boxShadow: isDark
                  ? [
                      BoxShadow(
                        color: _colors[i].withValues(alpha: 0.55),
                        blurRadius: 4,
                      ),
                    ]
                  : null,
            ),
          ),
        ],
      ],
    );
  }
}
