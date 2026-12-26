import 'dart:async' show unawaited;

import 'package:flutter/material.dart';

import '../anim_settings.dart' show isAnimationsOff, isReducedMotion;
import '../app_gradient.dart' show AppGradient, appGradient;
import '../client_album_resolver.dart' show ArtistAlbumSummary;
import '../src/rust/api/core.dart' show Track;
import '../src/rust/api/library.dart' show getSetting, setSetting;
import '../theme.dart' show activeThemePreset, isFlowLightPreset, isFlowSurfacePreset, isLavaGlassPreset;

enum DesktopNavTab {
  home,
  search,
  library,
  favorites,
  week,
  history,
  profile,
  settings,
  account,
  notifications,
  together,
  player,
  userProfile,
  artist,
  sharedPlaylist,
  album,
  collection,
}

enum DesktopSideMode { none, queue, lyrics, related }

const List<double> _desktopUiZoomStops = [0.9, 1.0, 1.1, 1.25];

double _normalizeDesktopUiZoom(double raw) {
  if (!raw.isFinite) return 1.0;
  var best = _desktopUiZoomStops[1];
  var bestDiff = double.infinity;
  for (final stop in _desktopUiZoomStops) {
    final diff = (raw - stop).abs();
    if (diff < bestDiff) {
      bestDiff = diff;
      best = stop;
    }
  }
  return best;
}

/// User-selected UI zoom factor (`0.9`, `1.0`, `1.1`, `1.25`) for Desktop shell.
final ValueNotifier<double> desktopUiZoom = ValueNotifier<double>(1.0);

/// Loads persisted desktop UI zoom from `'ui_desktop_zoom'`.
Future<void> initDesktopUiZoom() async {
  try {
    final raw = await getSetting(key: 'ui_desktop_zoom');
    if (raw == null || raw.trim().isEmpty) return;
    final parsed = double.tryParse(raw.trim());
    if (parsed != null) {
      desktopUiZoom.value = _normalizeDesktopUiZoom(parsed);
    }
  } catch (_) {}
}

/// Updates and persists desktop UI zoom (`0.9`, `1.0`, `1.1`, `1.25`).
Future<void> setDesktopUiZoom(double z) async {
  final next = _normalizeDesktopUiZoom(z);
  desktopUiZoom.value = next;
  try {
    await setSetting(key: 'ui_desktop_zoom', value: next.toString());
  } catch (_) {}
}

/// Shared navigation & layout state for the Windows / Desktop shell.
class DesktopNavController extends ChangeNotifier {
  DesktopNavTab tab = DesktopNavTab.home;
  DesktopNavTab previousTab = DesktopNavTab.home;
  String? activePlaylistId;
  String? activeUserHandle;
  String? activeArtistName;
  String? activeArtistSource;
  String? activeSharedCode;
  Track? activeAlbumSeed;
  ArtistAlbumSummary? activeCatalogAlbum;
  Object? activeCollection;
  String searchQuery = '';
  DesktopSideMode sideMode = DesktopSideMode.none;
  DesktopSideMode lastOpenSideMode = DesktopSideMode.queue;
  bool fullscreenPlayer = false;
  bool playerSideOpen = false;
  bool playerNavOpen = false;
  bool navHidden = false;
  bool railCollapsed = false;
  bool rightSideEnabled = true;
  double navWidth = DesktopTokens.navWidth;
  double sideWidth = DesktopTokens.sideWidth;
  int settingsTab = 0;
  int settingsFocusUpdateSeq = 0;

  bool get isPlayerExpanded =>
      tab == DesktopNavTab.player || fullscreenPlayer;

  bool get isPlaylistOpen =>
      tab == DesktopNavTab.library && activePlaylistId != null;

  Future<void> loadPersistedState() async {
    var changed = false;
    try {
      final raw = await getSetting(key: 'ui_desktop_nav_hidden');
      final next = raw?.trim() == '1';
      if (next != navHidden) {
        navHidden = next;
        changed = true;
      }
    } catch (_) {}
    try {
      final rawRailCollapsed = await getSetting(
        key: 'ui_desktop_rail_collapsed',
      );
      final nextRailCollapsed = rawRailCollapsed?.trim() == '1';
      if (nextRailCollapsed != railCollapsed) {
        railCollapsed = nextRailCollapsed;
        changed = true;
      }
    } catch (_) {}
    try {
      final rawRight = await getSetting(key: 'ui_desktop_right_side_enabled');
      final nextRight = rawRight == null ? true : rawRight.trim() != '0';
      if (nextRight != rightSideEnabled) {
        rightSideEnabled = nextRight;
        if (!nextRight) {
          sideMode = DesktopSideMode.none;
          playerSideOpen = false;
        }
        changed = true;
      }
    } catch (_) {}
    try {
      final rawNavW = await getSetting(key: 'ui_desktop_nav_width');
      final parsedNavW =
          rawNavW == null ? null : double.tryParse(rawNavW.trim());
      if (parsedNavW != null && parsedNavW.isFinite) {
        final nextNavW = parsedNavW
            .clamp(DesktopTokens.navMinWidth, DesktopTokens.navMaxWidth)
            .toDouble();
        if ((nextNavW - navWidth).abs() > 0.1) {
          navWidth = nextNavW;
          changed = true;
        }
      }
    } catch (_) {}
    try {
      final rawSideW = await getSetting(key: 'ui_desktop_side_width');
      final parsedSideW =
          rawSideW == null ? null : double.tryParse(rawSideW.trim());
      if (parsedSideW != null && parsedSideW.isFinite) {
        final nextSideW = parsedSideW
            .clamp(DesktopTokens.sideMinWidth, DesktopTokens.sideMaxWidth)
            .toDouble();
        if ((nextSideW - sideWidth).abs() > 0.1) {
          sideWidth = nextSideW;
          changed = true;
        }
      }
    } catch (_) {}
    if (changed) {
      notifyListeners();
    }
  }

  void setNavWidth(double width, {bool persist = false}) {
    if (!width.isFinite) return;
    final next = width
        .clamp(DesktopTokens.navMinWidth, DesktopTokens.navMaxWidth)
        .toDouble();
    final changed = (next - navWidth).abs() > 0.01;
    if (changed) {
      navWidth = next;
      notifyListeners();
    }
    if (persist) {
      unawaited(
        setSetting(
          key: 'ui_desktop_nav_width',
          value: navWidth.toStringAsFixed(1),
        ).catchError((_) {}),
      );
    }
  }

  void setSideWidth(double width, {bool persist = false}) {
    if (!width.isFinite) return;
    final next = width
        .clamp(DesktopTokens.sideMinWidth, DesktopTokens.sideMaxWidth)
        .toDouble();
    final changed = (next - sideWidth).abs() > 0.01;
    if (changed) {
      sideWidth = next;
      notifyListeners();
    }
    if (persist) {
      unawaited(
        setSetting(
          key: 'ui_desktop_side_width',
          value: sideWidth.toStringAsFixed(1),
        ).catchError((_) {}),
      );
    }
  }

  void resetNavWidth() => setNavWidth(DesktopTokens.navWidth, persist: true);

  void resetSideWidth() => setSideWidth(DesktopTokens.sideWidth, persist: true);

  void setRightSideEnabled(bool enabled) {
    if (rightSideEnabled == enabled) return;
    rightSideEnabled = enabled;
    if (!enabled) {
      if (sideMode != DesktopSideMode.none) {
        lastOpenSideMode = sideMode;
      }
      sideMode = DesktopSideMode.none;
      playerSideOpen = false;
    } else {
      sideMode = lastOpenSideMode == DesktopSideMode.none
          ? DesktopSideMode.queue
          : lastOpenSideMode;
    }
    notifyListeners();
    unawaited(
      setSetting(
        key: 'ui_desktop_right_side_enabled',
        value: enabled ? '1' : '0',
      ).catchError((_) {}),
    );
  }

  void setNavHidden(bool hidden) {
    if (navHidden == hidden) return;
    navHidden = hidden;
    notifyListeners();
    unawaited(
      setSetting(
        key: 'ui_desktop_nav_hidden',
        value: hidden ? '1' : '0',
      ).catchError((_) {}),
    );
  }

  void toggleNavHidden() => setNavHidden(!navHidden);

  void setRailCollapsed(bool collapsed) {
    if (railCollapsed == collapsed) return;
    railCollapsed = collapsed;
    notifyListeners();
    unawaited(
      setSetting(
        key: 'ui_desktop_rail_collapsed',
        value: collapsed ? '1' : '0',
      ).catchError((_) {}),
    );
  }

  void toggleRailCollapsed() => setRailCollapsed(!railCollapsed);

  void setPlayerNavOpen(bool open) {
    final next = isPlayerExpanded && open;
    if (playerNavOpen == next) return;
    playerNavOpen = next;
    notifyListeners();
  }

  void togglePlayerNav() {
    if (!isPlayerExpanded) return;
    setPlayerNavOpen(!playerNavOpen);
  }

  void selectTab(DesktopNavTab next) {
    final closeFullscreen = next != DesktopNavTab.player && fullscreenPlayer;
    if (tab == next &&
        activePlaylistId == null &&
        !closeFullscreen &&
        !playerSideOpen &&
        !playerNavOpen) {
      return;
    }
    if (tab != next && tab != DesktopNavTab.player) {
      previousTab = tab;
    }
    fullscreenPlayer = next == DesktopNavTab.player;
    playerSideOpen = false;
    playerNavOpen = false;
    tab = next;
    activePlaylistId = null;
    notifyListeners();
  }

  void openPlaylist(String id) {
    if (tab == DesktopNavTab.library &&
        activePlaylistId == id &&
        !fullscreenPlayer &&
        !playerSideOpen &&
        !playerNavOpen) {
      return;
    }
    if (tab != DesktopNavTab.player) {
      previousTab = tab;
    }
    fullscreenPlayer = false;
    playerSideOpen = false;
    playerNavOpen = false;
    tab = DesktopNavTab.library;
    activePlaylistId = id;
    notifyListeners();
  }

  void setSearchQuery(String q) {
    if (searchQuery == q) return;
    searchQuery = q;
    notifyListeners();
  }

  void setSideMode(DesktopSideMode mode) {
    if (!rightSideEnabled && mode != DesktopSideMode.none) {
      lastOpenSideMode = mode;
      return;
    }
    if (mode != DesktopSideMode.none) {
      lastOpenSideMode = mode;
    }
    if (sideMode == mode) return;
    sideMode = mode;
    notifyListeners();
  }

  void toggleSide(DesktopSideMode mode) {
    if (!rightSideEnabled) return;
    final DesktopSideMode next;
    if (sideMode == DesktopSideMode.none) {
      next = mode != DesktopSideMode.none
          ? mode
          : (lastOpenSideMode != DesktopSideMode.none
              ? lastOpenSideMode
              : DesktopSideMode.queue);
    } else {
      next = (mode == DesktopSideMode.none || sideMode == mode)
          ? DesktopSideMode.none
          : mode;
    }
    if (next != DesktopSideMode.none) {
      lastOpenSideMode = next;
    }
    if (sideMode == next) return;
    sideMode = next;
    notifyListeners();
  }

  void togglePlayerSide([DesktopSideMode? preferred]) {
    if (!rightSideEnabled || tab != DesktopNavTab.player) return;
    if (playerSideOpen) {
      playerSideOpen = false;
      notifyListeners();
      return;
    }
    final nextMode = preferred ??
        (sideMode != DesktopSideMode.none
            ? sideMode
            : (lastOpenSideMode == DesktopSideMode.none
                ? DesktopSideMode.queue
                : lastOpenSideMode));
    if (nextMode != DesktopSideMode.none) {
      lastOpenSideMode = nextMode;
      sideMode = nextMode;
    }
    playerSideOpen = true;
    notifyListeners();
  }

  void setFullscreenPlayer(bool open) {
    if (open) {
      if (fullscreenPlayer && tab == DesktopNavTab.player) return;
      if (tab != DesktopNavTab.player) {
        previousTab = tab;
      }
      fullscreenPlayer = true;
      playerSideOpen = false;
      playerNavOpen = false;
      tab = DesktopNavTab.player;
      activePlaylistId = null;
      notifyListeners();
    } else {
      if (!fullscreenPlayer && tab != DesktopNavTab.player) return;
      fullscreenPlayer = false;
      playerSideOpen = false;
      playerNavOpen = false;
      if (tab == DesktopNavTab.player) {
        tab = previousTab == DesktopNavTab.player
            ? DesktopNavTab.home
            : previousTab;
      }
      notifyListeners();
    }
  }

  void toggleExpandedPlayer() => setFullscreenPlayer(!fullscreenPlayer);

  void openUserProfileView(String handle) {
    if (tab != DesktopNavTab.userProfile) {
      previousTab = tab;
    }
    fullscreenPlayer = false;
    playerSideOpen = false;
    playerNavOpen = false;
    activeUserHandle = handle;
    activePlaylistId = null;
    tab = DesktopNavTab.userProfile;
    notifyListeners();
  }

  void openArtistView(String name, {String? source}) {
    if (tab != DesktopNavTab.artist) {
      previousTab = tab;
    }
    fullscreenPlayer = false;
    playerSideOpen = false;
    playerNavOpen = false;
    activeArtistName = name;
    activeArtistSource = source;
    activePlaylistId = null;
    tab = DesktopNavTab.artist;
    notifyListeners();
  }

  void openSharedPlaylistView(String code) {
    if (tab != DesktopNavTab.sharedPlaylist) {
      previousTab = tab;
    }
    fullscreenPlayer = false;
    playerSideOpen = false;
    playerNavOpen = false;
    activeSharedCode = code;
    activePlaylistId = null;
    tab = DesktopNavTab.sharedPlaylist;
    notifyListeners();
  }

  void openAlbumView(Track seed) {
    if (tab != DesktopNavTab.album) {
      previousTab = tab;
    }
    fullscreenPlayer = false;
    playerSideOpen = false;
    playerNavOpen = false;
    activePlaylistId = null;
    activeAlbumSeed = seed;
    activeCatalogAlbum = null;
    tab = DesktopNavTab.album;
    notifyListeners();
  }

  void openCatalogAlbumView(ArtistAlbumSummary album) {
    if (tab != DesktopNavTab.album) {
      previousTab = tab;
    }
    fullscreenPlayer = false;
    playerSideOpen = false;
    playerNavOpen = false;
    activePlaylistId = null;
    activeAlbumSeed = album.toSyntheticSeedTrack();
    activeCatalogAlbum = album;
    tab = DesktopNavTab.album;
    notifyListeners();
  }

  void openCollectionView(Object collection) {
    if (tab != DesktopNavTab.collection) {
      previousTab = tab;
    }
    fullscreenPlayer = false;
    playerSideOpen = false;
    playerNavOpen = false;
    activePlaylistId = null;
    activeCollection = collection;
    tab = DesktopNavTab.collection;
    notifyListeners();
  }

  /// Opens Desktop Settings directly on tab 4 («Память и данные» / «О приложении»)
  /// and triggers a scroll + highlight on the Update section.
  void openSettingsUpdates() {
    settingsTab = 4;
    settingsFocusUpdateSeq++;
    if (tab != DesktopNavTab.settings) {
      previousTab = tab;
    }
    fullscreenPlayer = false;
    playerSideOpen = false;
    playerNavOpen = false;
    activePlaylistId = null;
    tab = DesktopNavTab.settings;
    notifyListeners();
  }

  void goBack() {
    fullscreenPlayer = false;
    playerSideOpen = false;
    playerNavOpen = false;
    activePlaylistId = null;
    tab = (previousTab == DesktopNavTab.player || previousTab == tab)
        ? DesktopNavTab.home
        : previousTab;
    notifyListeners();
  }
}

/// Exposes [DesktopNavController] to descendants inside [DesktopShell] so
/// shared navigation helpers (`openArtist`, `openUserProfile`, dialogs) can
/// route inline on Desktop while preserving mobile routes when `null`.
class DesktopNavScope extends InheritedNotifier<DesktopNavController> {
  const DesktopNavScope({
    super.key,
    required DesktopNavController nav,
    required super.child,
  }) : super(notifier: nav);

  static DesktopNavController? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<DesktopNavScope>()?.notifier;

  static DesktopNavController? peek(BuildContext context) =>
      context.getInheritedWidgetOfExactType<DesktopNavScope>()?.notifier;
}

/// Poly Desktop Material 3 dark visual tokens matching `server/src/desktop/index.html`.
abstract final class DesktopTokens {
  static const double shellGap = 4.0;
  static const double shellPadding = 0.0;
  static const double navWidth = 236.0;
  static const double navMinWidth = 180.0;
  static const double navMaxWidth = 360.0;
  static const double navCompactWidth = 76.0;
  static const double sideWidth = 340.0;
  static const double sideMinWidth = 260.0;
  static const double sideMaxWidth = 540.0;
  static const double barHeight = 80.0;
  static const double barRadius = 12.0;
  static const double panelRadius = 0.0;
  static const double tileRadius = 24.0;
  static const double cardRadius = 20.0;
  static const double searchBarHeight = 48.0;
  static const double navItemHeight = 42.0;
  static const double topBarHeight = 68.0;

  // Fallback dark M3 palette constants matching `server/src/desktop/index.html`.
  static const Color bg = Color(0xFF141318);
  static const Color s0 = Color(0xFF0F0D13);
  static const Color s1 = Color(0xFF1C1B20);
  static const Color s2 = Color(0xFF201F24);
  static const Color s3 = Color(0xFF2B292F);
  static const Color s4 = Color(0xFF36343A);
  static const Color fg = Color(0xFFE6E1E9);
  static const Color mut = Color(0xFFCAC4CF);
  static const Color out = Color(0xFF938F99);
  static const Color outv = Color(0xFF48454E);
  static const Color ok = Color(0xFF7FDCA4);
  static const Color err = Color(0xFFFFB4AB);

  static bool isGlass([AppGradient? grad]) {
    if (isReducedMotion || isAnimationsOff) return false;
    final g = grad ?? appGradient.value;
    return g.mode == 'track' || g.on;
  }

  /// True when the user enabled «Яркий градиент (как в браузере)» alongside an
  /// active backdrop mode, letting the rich multi-lobe glow shine through panels.
  static bool isVividGlass([AppGradient? grad]) =>
      isGlass(grad) && (grad ?? appGradient.value).vivid;

  /// In flat mode (`appGradient.mode == 'off'`, default), every panel uses 100%
  /// opaque uniform Material 3 surfaces derived from the active [ColorScheme].
  /// When a background gradient/track backdrop is enabled, panels become frosted.
  static Color shellBackground(BuildContext context, {bool? glass}) {
    if (isFlowSurfacePreset()) {
      return Theme.of(context).colorScheme.surface.withValues(alpha: 1.0);
    }
    final useGlass = glass ?? isGlass();
    if (useGlass) return Colors.transparent;
    return Theme.of(context).colorScheme.surface.withValues(alpha: 1.0);
  }

  static const Color _charcoalBase = Color(0xFF161618);
  static const Color _charcoalElevated = Color(0xFF1F1F22);

  /// Live dominant color published by `DesktopShellBackdrop` in `track`/`pinned`
  /// modes so opaque overlays (search dropdown, menus, dialogs) and the bottom
  /// bar harmonize with the active cover/gradient backdrop.
  static final ValueNotifier<Color?> activeBackdropColor = ValueNotifier<Color?>(
    null,
  );

  static Color _surfaceTintSeed(BuildContext context, [AppGradient? grad]) {
    final g = grad ?? appGradient.value;
    if (g.mode == 'color' && g.color != null) {
      return g.color!.withValues(alpha: 1.0);
    }
    if ((g.mode == 'track' || g.mode == 'pinned') &&
        activeBackdropColor.value != null) {
      return activeBackdropColor.value!.withValues(alpha: 1.0);
    }
    return Theme.of(context).colorScheme.primary.withValues(alpha: 1.0);
  }

  static Color navSurface(BuildContext context, {bool? glass}) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    if (isLight) {
      if (isFlowLightPreset()) return const Color(0xFFECEAE3);
      final useGlass = glass ?? isGlass();
      final base = Theme.of(context).colorScheme.surfaceContainerLow.withValues(alpha: 1.0);
      return useGlass ? base.withValues(alpha: 0.92) : base;
    }
    if (isFlowSurfacePreset()) {
      return const Color(0xFF050507);
    }
    final useGlass = glass ?? isGlass();
    if (!useGlass) return solidSurfaceLow(context);
    final vivid = isVividGlass();
    final base = Theme.of(context).colorScheme.surfaceContainerLow.withValues(alpha: 1.0);
    final solid = Color.lerp(base, _charcoalBase, vivid ? 0.14 : 0.28) ?? _charcoalBase;
    return solid.withValues(alpha: vivid ? 0.44 : 0.64);
  }

  static Color mainSurface(BuildContext context, {bool? glass}) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    if (isLight) {
      return Theme.of(context).colorScheme.surface.withValues(alpha: 1.0);
    }
    if (isFlowSurfacePreset()) {
      return const Color(0xFF000000);
    }
    final useGlass = glass ?? isGlass();
    if (!useGlass) return solidSurfaceLow(context);
    final vivid = isVividGlass();
    final base = Theme.of(context).colorScheme.surfaceContainerLow.withValues(alpha: 1.0);
    final solid = Color.lerp(base, _charcoalBase, vivid ? 0.12 : 0.26) ?? _charcoalBase;
    return solid.withValues(alpha: vivid ? 0.38 : 0.66);
  }

  static Color sideSurface(BuildContext context, {bool? glass}) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    if (isLight) {
      if (isFlowLightPreset()) return const Color(0xFFECEAE3);
      final useGlass = glass ?? isGlass();
      final base = Theme.of(context).colorScheme.surfaceContainerLow.withValues(alpha: 1.0);
      return useGlass ? base.withValues(alpha: 0.92) : base;
    }
    if (isFlowSurfacePreset()) {
      return const Color(0xFF050507);
    }
    final useGlass = glass ?? isGlass();
    if (!useGlass) return solidSurfaceLow(context);
    final vivid = isVividGlass();
    final base = Theme.of(context).colorScheme.surfaceContainerLow.withValues(alpha: 1.0);
    final solid = Color.lerp(base, _charcoalBase, vivid ? 0.12 : 0.26) ?? _charcoalBase;
    return solid.withValues(alpha: vivid ? 0.34 : 0.64);
  }

  static Color barSurface(BuildContext context, {bool? glass}) {
    final isLight = Theme.of(context).brightness == Brightness.light;
    if (isLight) {
      if (isFlowLightPreset()) return const Color(0xFFF4F3EE);
      return const Color(0xFFECEAE3);
    }
    if (isFlowSurfacePreset() && appGradient.value.mode == 'off') {
      return const Color(0xFF000000);
    }
    final useGlass = glass ?? isGlass();
    if (!useGlass) return solidSurface(context);
    final vivid = isVividGlass();
    final seed = _surfaceTintSeed(context);
    final base = Color.alphaBlend(
      seed.withValues(alpha: vivid ? 0.15 : 0.10),
      Theme.of(context).colorScheme.surfaceContainerLow.withValues(alpha: 1.0),
    );
    final solid = Color.lerp(base, _charcoalBase, vivid ? 0.10 : 0.22) ?? _charcoalBase;
    return solid.withValues(alpha: vivid ? 0.40 : 0.64);
  }

  /// 100% opaque (`alpha == 1.0`) theme-tinted M3 dark tonal container helpers
  /// derived from the active [ColorScheme], even when `glassTheme` is active.
  /// When a curated [PolyThemePreset] is active, preserves its exact OLED/matte
  /// surface ladder without washing blacks into grey.
  static Color solidSurfaceLowest(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (activeThemePreset() != null) {
      return cs.surfaceContainerLowest.withValues(alpha: 1.0);
    }
    return Color.alphaBlend(
      cs.primary.withValues(alpha: 0.03),
      cs.surfaceContainerLowest.withValues(alpha: 1.0),
    );
  }

  static Color solidSurfaceLow(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (activeThemePreset() != null) {
      return cs.surfaceContainerLow.withValues(alpha: 1.0);
    }
    return Color.alphaBlend(
      cs.primary.withValues(alpha: 0.05),
      cs.surfaceContainerLow.withValues(alpha: 1.0),
    );
  }

  static Color solidSurface(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (activeThemePreset() != null) {
      return cs.surfaceContainer.withValues(alpha: 1.0);
    }
    return Color.alphaBlend(
      cs.primary.withValues(alpha: 0.07),
      cs.surfaceContainer.withValues(alpha: 1.0),
    );
  }

  static Color solidSurfaceHigh(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (activeThemePreset() != null) {
      return cs.surfaceContainerHigh.withValues(alpha: 1.0);
    }
    return Color.alphaBlend(
      cs.primary.withValues(alpha: 0.09),
      cs.surfaceContainerHigh.withValues(alpha: 1.0),
    );
  }

  static Color solidSurfaceHighest(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (activeThemePreset() != null) {
      return cs.surfaceContainerHighest.withValues(alpha: 1.0);
    }
    return Color.alphaBlend(
      cs.primary.withValues(alpha: 0.12),
      cs.surfaceContainerHighest.withValues(alpha: 1.0),
    );
  }

  static Color dialogSurface(BuildContext context) {
    if (Theme.of(context).brightness == Brightness.light) {
      return Theme.of(context)
          .colorScheme
          .surfaceContainerLowest
          .withValues(alpha: 1.0);
    }
    if (isFlowSurfacePreset()) {
      return const Color(0xFF0C0C10);
    }
    if (isLavaGlassPreset()) {
      return const Color(0xFF0A0B0F).withValues(alpha: 0.90);
    }
    final seed = _surfaceTintSeed(context);
    final boost = isVividGlass() ? 0.17 : (isGlass() ? 0.13 : 0.08);
    return Color.alphaBlend(
      seed.withValues(alpha: boost),
      Theme.of(context).colorScheme.surfaceContainerLow.withValues(alpha: 1.0),
    );
  }

  static Color menuSurface(BuildContext context) {
    if (Theme.of(context).brightness == Brightness.light) {
      return Theme.of(context)
          .colorScheme
          .surfaceContainerLowest
          .withValues(alpha: 1.0);
    }
    if (isFlowSurfacePreset() && appGradient.value.mode == 'off') {
      return const Color(0xFF111116);
    }
    if (isLavaGlassPreset()) {
      return const Color(0xFF0E1015).withValues(alpha: 0.94);
    }
    final seed = _surfaceTintSeed(context);
    final boost = isVividGlass() ? 0.20 : (isGlass() ? 0.15 : 0.10);
    return Color.alphaBlend(
      seed.withValues(alpha: boost),
      Theme.of(context).colorScheme.surfaceContainer.withValues(alpha: 1.0),
    );
  }

  static RoundedRectangleBorder dialogShape(
    BuildContext context, {
    double radius = 28.0,
  }) {
    if (Theme.of(context).brightness == Brightness.light) {
      return RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(radius),
        side: BorderSide(
          color: const Color(0xFF0C0C0E).withValues(alpha: 0.12),
          width: 1.0,
        ),
      );
    }
    if (isFlowSurfacePreset()) {
      return RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(radius),
        side: BorderSide(
          color: Colors.white.withValues(alpha: 0.10),
          width: 1.0,
        ),
      );
    }
    if (isLavaGlassPreset()) {
      return RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(radius),
        side: BorderSide(
          color: Colors.white.withValues(alpha: 0.085),
          width: 0.85,
        ),
      );
    }
    final tint = Color.alphaBlend(
      _surfaceTintSeed(context).withValues(alpha: 0.36),
      Colors.white,
    );
    return RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(radius),
      side: BorderSide(color: tint.withValues(alpha: 0.16), width: 1.0),
    );
  }

  static RoundedRectangleBorder menuShape(
    BuildContext context, {
    double radius = 18.0,
  }) {
    if (Theme.of(context).brightness == Brightness.light) {
      return RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(radius),
        side: BorderSide(
          color: const Color(0xFF0C0C0E).withValues(alpha: 0.12),
          width: 1.0,
        ),
      );
    }
    if (isFlowSurfacePreset()) {
      return RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(radius),
        side: BorderSide(
          color: Colors.white.withValues(alpha: 0.10),
          width: 1.0,
        ),
      );
    }
    if (isLavaGlassPreset()) {
      return RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(radius),
        side: BorderSide(
          color: Colors.white.withValues(alpha: 0.085),
          width: 0.85,
        ),
      );
    }
    final tint = Color.alphaBlend(
      _surfaceTintSeed(context).withValues(alpha: 0.38),
      Colors.white,
    );
    return RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(radius),
      side: BorderSide(color: tint.withValues(alpha: 0.18), width: 1.0),
    );
  }

  static Color cardSurface(BuildContext context, {bool? glass}) {
    if (Theme.of(context).brightness == Brightness.light) {
      return Theme.of(context)
          .colorScheme
          .surfaceContainerLow
          .withValues(alpha: 1.0);
    }
    if (isFlowSurfacePreset()) {
      return const Color(0xFF0D0D11);
    }
    if (isLavaGlassPreset()) {
      return const Color(0xFF12151C).withValues(alpha: 0.52);
    }
    final useGlass = glass ?? isGlass();
    if (!useGlass) return solidSurface(context);
    final vivid = isVividGlass();
    final base = Theme.of(context).colorScheme.surfaceContainerHigh.withValues(alpha: 1.0);
    final solid = Color.lerp(base, _charcoalElevated, vivid ? 0.10 : 0.20) ?? _charcoalElevated;
    return solid.withValues(alpha: vivid ? 0.34 : 0.48);
  }

  static Color elevatedSurface(BuildContext context, {bool? glass}) {
    if (Theme.of(context).brightness == Brightness.light) {
      return Theme.of(context)
          .colorScheme
          .surfaceContainerHigh
          .withValues(alpha: 1.0);
    }
    if (isFlowSurfacePreset()) {
      return const Color(0xFF16161C);
    }
    if (isLavaGlassPreset()) {
      return const Color(0xFF1A1F29).withValues(alpha: 0.64);
    }
    final useGlass = glass ?? isGlass();
    if (!useGlass) return solidSurfaceHigh(context);
    final vivid = isVividGlass();
    final base = Theme.of(context).colorScheme.surfaceContainerHighest.withValues(alpha: 1.0);
    final solid = Color.lerp(base, _charcoalElevated, vivid ? 0.10 : 0.18) ?? _charcoalElevated;
    return solid.withValues(alpha: vivid ? 0.46 : 0.58);
  }

  static Color searchSurface(
    BuildContext context, {
    bool? glass,
    bool ambient = false,
  }) {
    final useGlass = glass ?? isGlass();
    if (!useGlass) return solidSurfaceHigh(context);
    final vivid = isVividGlass();
    final base = Theme.of(context).colorScheme.surfaceContainerHigh;
    if (ambient) return base.withValues(alpha: vivid ? 0.36 : 0.48);
    return base.withValues(alpha: vivid ? 0.34 : 0.44);
  }

  static Border? panelBorder(BuildContext context, {bool? glass}) {
    if (isFlowLightPreset()) {
      return Border.all(
        color: const Color(0xFF0C0C0E).withValues(alpha: 0.09),
        width: 1.0,
      );
    }
    if (isFlowSurfacePreset()) {
      return Border.all(
        color: Colors.white.withValues(alpha: 0.085),
        width: 1.0,
      );
    }
    final useGlass = glass ?? isGlass();
    if (!useGlass) {
      return Border.all(
        color: Theme.of(context).colorScheme.outlineVariant.withValues(alpha: 0.24),
        width: 1.0,
      );
    }
    return Border.all(
      color: Colors.white.withValues(alpha: isVividGlass() ? 0.12 : 0.10),
      width: 1.0,
    );
  }

  static BoxDecoration panelDecoration(
    BuildContext context, {
    Color? color,
    double radius = panelRadius,
    bool? glass,
  }) {
    final useGlass = glass ?? isGlass();
    return BoxDecoration(
      color: color ?? mainSurface(context, glass: useGlass),
      borderRadius: radius > 0 ? BorderRadius.circular(radius) : BorderRadius.zero,
      border: radius > 0 ? panelBorder(context, glass: useGlass) : null,
    );
  }

  static double computeUiScale(Size size, double zoom) {
    final autoScale = (size.width >= 3000 && size.height >= 1600)
        ? 1.28
        : (size.width >= 2100 && size.height >= 1150 ? 1.12 : 1.0);
    final safeZoom = zoom.isFinite ? zoom : 1.0;
    return (autoScale * safeZoom).clamp(0.85, 1.65);
  }
}
