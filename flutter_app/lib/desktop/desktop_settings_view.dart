import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import '../poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../anim_settings.dart';
import '../api.dart';
import '../app_gradient.dart';
import '../art.dart';
import '../audio.dart';
import '../avatar.dart';
import '../color_pipette.dart';
import '../confirm_dialog.dart';
import '../dont_recommend_sheet.dart' show showHiddenWaveItemsDialog;
import '../downloads_page.dart';
import '../feedback_sheet.dart';
import '../flow_surface.dart' show FlowTextVeil;
import '../history.dart';
import '../i18n.dart';
import '../import_page.dart';
import '../library_page.dart' show playlistsVersion;
import '../main.dart';
import '../music_folder.dart';
import '../notifications.dart';
import '../offline_manager.dart';
import '../poly_minimal_icons.dart';
import '../poly_settings_controls.dart';
import '../profile_model.dart';
import '../profile_page.dart';
import '../profile_theme_source_card.dart';
import '../settings_page.dart';
import '../smart_wave.dart';
import '../social.dart';
import '../track_radio.dart'
    show
        setTrackRadioDiscoveryMode,
        setTrackRadioFilterVariants,
        setTrackRadioLiveAdapt,
        setTrackRadioSeamless,
        trackRadioDiscoveryMode,
        trackRadioFilterVariants,
        trackRadioLiveAdapt,
        trackRadioSeamless;
import '../wave_taste_picker.dart'
    show WaveFollowedArtistsPreview, showWaveTastePickerDialog;
import '../src/rust/api/core.dart';
import '../src/rust/api/library.dart';
import '../src/rust/api/win_audio.dart';
import '../theme.dart';
import '../updater.dart';
import '../year_review_data.dart';
import '../year_review_page.dart';
import 'desktop_dialogs.dart';
import 'desktop_hotkeys.dart';
import 'desktop_motion.dart';
import 'desktop_theme_tokens.dart';
import 'discord_rpc_service.dart';
import 'win_platform_service.dart';

bool get _inWidgetTest =>
    WidgetsBinding.instance.runtimeType.toString().contains('Test');

PolyAudioHandler? _safeAudio() {
  try {
    return audio;
  } catch (_) {
    return null;
  }
}

const _accentNames = <String, String>{
  'violet': 'Фиолетовый',
  'indigo': 'Индиго',
  'blue': 'Синий',
  'sky': 'Небесный',
  'teal': 'Бирюзовый',
  'green': 'Зелёный',
  'lime': 'Лайм',
  'amber': 'Янтарный',
  'orange': 'Оранжевый',
  'crimson': 'Алый',
  'pink': 'Розовый',
  'magenta': 'Пурпурный',
};

enum _InterfaceSubView { root, appearance, themeLibrary }

/// 1:1 `/desktop` M3 Dark Settings view (`V.settings`).
/// Normalizes desktop `stream_kbps` values to match mobile (`'0'`/`'160'`/`'64'`),
/// migrating legacy `'128'` to `'160'` so YouTube never drops to 48 kbps HE-AAC.
String normalizeDesktopStreamKbps(String? raw) => switch (raw?.trim()) {
      '160' || '128' => '160',
      '64' => '64',
      _ => '0',
    };

class DesktopSettingsView extends StatefulWidget {
  const DesktopSettingsView({super.key, required this.nav});

  final DesktopNavController nav;

  @override
  State<DesktopSettingsView> createState() => _DesktopSettingsViewState();
}

class _DesktopSettingsViewState extends State<DesktopSettingsView> {
  final ScrollController _scrollCtrl = ScrollController();
  final GlobalKey _updateSectionKey = GlobalKey();
  final GlobalKey _feedbackSectionKey = GlobalKey();
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  bool _searchOpen = false;
  String _searchQuery = '';
  int _tab = 0;
  _InterfaceSubView _interfaceSubView = _InterfaceSubView.root;
  int _lastUpdateFocusSeq = 0;
  bool _highlightUpdateCard = false;
  bool _highlightFeedbackCard = false;
  Timer? _highlightTimer;
  Timer? _focusRetryTimer;
  Timer? _feedbackHighlightTimer;
  Timer? _feedbackFocusRetryTimer;

  // Appearance / backdrop picks
  List<Track> _coverCandidates = const [];
  String? _pinnedArtUrl;
  bool _loadingCovers = false;
  bool _coversLoaded = false;

  // Wave & lazy tab load guards
  bool _waveRefreshed = false;
  bool _shakingWave = false;
  List<FollowedArtist> _waveFollowedArtists = const [];
  bool _playbackLoaded = false;
  bool _storageLoaded = false;
  bool _appVersionLoaded = false;
  bool _listenCountLoaded = false;

  // Playback settings
  String _streamKbps = '0';
  int _fadeSec = 0;
  bool _normLoudness = true;
  List<String> _wasapiDevices = const [];
  String? _selectedWasapiDevice;
  bool _loadingPlayback = false;

  // Storage & app info
  bool _loadingStorage = false;
  int _cacheCount = 0;
  double _cacheMb = 0;
  int _downloadsCount = 0;
  double _downloadsMb = 0;
  int _cacheLimitMb = 2048;
  int _listenCount = 0;
  int _searchCount = 0;
  String _versionLabel = 'Poly Music Desktop';

  bool get _isLinux =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.linux;

  bool get _isDesktopNative =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux);

  String get _outputDeviceLabel => _isLinux
      ? tr('Устройство вывода (ALSA / PipeWire)')
      : tr('Устройство вывода (WASAPI)');

  @override
  void initState() {
    super.initState();
    _tab = widget.nav.settingsTab.clamp(0, 4);
    _lastUpdateFocusSeq = widget.nav.settingsFocusUpdateSeq;
    widget.nav.addListener(_onNavUpdateFocus);
    historyVersion.addListener(_onHistoryChanged);
    _loadInitial();
    if (_lastUpdateFocusSeq > 0) {
      _focusUpdateSection(fromInit: true);
    }
  }

  @override
  void didUpdateWidget(covariant DesktopSettingsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.nav != widget.nav) {
      oldWidget.nav.removeListener(_onNavUpdateFocus);
      widget.nav.addListener(_onNavUpdateFocus);
      _onNavUpdateFocus();
    }
  }

  @override
  void dispose() {
    widget.nav.removeListener(_onNavUpdateFocus);
    _highlightTimer?.cancel();
    _focusRetryTimer?.cancel();
    _feedbackHighlightTimer?.cancel();
    _feedbackFocusRetryTimer?.cancel();
    _scrollCtrl.dispose();
    _searchCtrl.dispose();
    _searchFocus.dispose();
    historyVersion.removeListener(_onHistoryChanged);
    super.dispose();
  }

  void _onNavUpdateFocus() {
    if (!mounted) return;
    final seq = widget.nav.settingsFocusUpdateSeq;
    if (seq != _lastUpdateFocusSeq) {
      _lastUpdateFocusSeq = seq;
      _focusUpdateSection();
    }
  }

  void _focusUpdateSection({bool fromInit = false}) {
    widget.nav.settingsTab = 4;
    if (_searchCtrl.text.isNotEmpty) {
      _searchCtrl.clear();
    }
    _searchFocus.unfocus();
    if (fromInit) {
      _tab = 4;
      _searchOpen = false;
      _searchQuery = '';
      _interfaceSubView = _InterfaceSubView.root;
      _highlightUpdateCard = true;
    } else if (mounted) {
      setState(() {
        _tab = 4;
        _searchOpen = false;
        _searchQuery = '';
        _interfaceSubView = _InterfaceSubView.root;
        _highlightUpdateCard = true;
      });
    }

    _highlightTimer?.cancel();
    _highlightTimer = Timer(const Duration(milliseconds: 1800), () {
      if (mounted && _highlightUpdateCard) {
        setState(() => _highlightUpdateCard = false);
      }
    });

    if (!_inWidgetTest) {
      _ensureTabLoaded(4);
      unawaited(_loadStorageState());
      if (AppUpdater.instance.available == null &&
          !AppUpdater.instance.isReadyToRestart) {
        unawaited(AppUpdater.instance.checkForUpdates(silent: true));
      }
    }

    var scrolled = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      scrolled = _ensureUpdateSectionVisible();
    });
    _focusRetryTimer?.cancel();
    _focusRetryTimer = Timer(const Duration(milliseconds: 120), () {
      if (!mounted) return;
      if (!scrolled) {
        _ensureUpdateSectionVisible();
      }
    });
  }

  bool _ensureUpdateSectionVisible() {
    if (!mounted) return false;
    final ctx = _updateSectionKey.currentContext;
    if (ctx == null) return false;
    Scrollable.ensureVisible(
      ctx,
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
      alignment: 0.4,
    );
    return true;
  }

  void _focusFeedbackSection() {
    setState(() => _highlightFeedbackCard = true);
    _feedbackHighlightTimer?.cancel();
    _feedbackHighlightTimer = Timer(const Duration(milliseconds: 1800), () {
      if (mounted && _highlightFeedbackCard) {
        setState(() => _highlightFeedbackCard = false);
      }
    });

    var scrolled = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      scrolled = _ensureFeedbackSectionVisible();
    });
    _feedbackFocusRetryTimer?.cancel();
    _feedbackFocusRetryTimer = Timer(const Duration(milliseconds: 120), () {
      if (!mounted) return;
      if (!scrolled) {
        _ensureFeedbackSectionVisible();
      }
    });
  }

  bool _ensureFeedbackSectionVisible() {
    if (!mounted) return false;
    final ctx = _feedbackSectionKey.currentContext;
    if (ctx == null) return false;
    Scrollable.ensureVisible(
      ctx,
      duration: const Duration(milliseconds: 280),
      curve: Curves.easeOutCubic,
      alignment: 0.45,
    );
    return true;
  }

  void _onHistoryChanged() {
    _listenCountLoaded = false;
    if (!_inWidgetTest && _tab == 4) {
      unawaited(_refreshListenCount());
    }
  }

  Future<void> _refreshListenCount() async {
    try {
      final hist = await listenHistory();
      _listenCountLoaded = true;
      if (mounted) setState(() => _listenCount = hist.length);
    } catch (_) {}
  }

  Future<void> _loadInitial() async {
    if (_inWidgetTest) {
      return;
    }
    _ensureTabLoaded(_tab);
  }

  void _ensureTabLoaded(int tab) {
    if (_inWidgetTest) return;
    if (!_appVersionLoaded) {
      _appVersionLoaded = true;
      unawaited(_loadAppVersion());
    }
    switch (tab) {
      case 0:
        if (!_coversLoaded) unawaited(_loadCoverCandidates());
      case 1:
        if (!_playbackLoaded) unawaited(_loadPlaybackState());
        if (!_storageLoaded) unawaited(_loadStorageState());
      case 2:
        if (!_waveRefreshed) {
          _waveRefreshed = true;
          unawaited(_safeRefreshWave());
          unawaited(_loadWaveFollowedArtists());
        }
      case 4:
        if (!_storageLoaded) unawaited(_loadStorageState());
      default:
        break;
    }
  }

  Future<void> _safeRefreshWave() async {
    try {
      await refreshWaveState();
    } catch (_) {}
  }

  Future<void> _loadWaveFollowedArtists() async {
    if (_inWidgetTest) return;
    try {
      final list = await followed();
      if (mounted) setState(() => _waveFollowedArtists = list);
    } catch (_) {}
  }

  Future<void> _openWaveTastePicker() async {
    await showWaveTastePickerDialog(context);
    if (mounted) unawaited(_loadWaveFollowedArtists());
  }

  Future<void> _onShakeWave() async {
    if (_shakingWave) return;
    tick();
    setState(() => _shakingWave = true);
    final gen = Api.instance.sessionGeneration;
    try {
      final ok = await shakeSmartWave();
      if (!mounted || Api.instance.sessionGeneration != gen) {
        return;
      }
      if (!ok) {
        _snack(tr('Не удалось обновить волну — попробуй ещё раз'));
        return;
      }
      _rebuildWaveIfPlaying();
      _snack(tr('Волна встряхнута — подбираю свежий поток'));
    } catch (_) {
      if (mounted && Api.instance.sessionGeneration == gen) {
        _snack(tr('Не удалось обновить волну — попробуй ещё раз'));
      }
    } finally {
      if (mounted) setState(() => _shakingWave = false);
    }
  }

  Future<void> _loadCoverCandidates() async {
    if (_loadingCovers) return;
    _loadingCovers = true;
    try {
      final pinned = await resolvePinnedShowcaseArt();
      List<Track> favs = const [];
      try {
        favs = await favorites();
      } catch (_) {}
      List<(Track, DateTime)> hist = const [];
      try {
        hist = await listenHistory();
        _listenCountLoaded = true;
      } catch (_) {}
      final seen = <String>{};
      final items = <Track>[];
      for (final t in [...favs, for (final (ht, _) in hist) ht]) {
        final art = t.artwork;
        if (art != null && art.isNotEmpty && seen.add(art)) {
          items.add(t);
          if (items.length >= 16) break;
        }
      }
      _coversLoaded = true;
      if (!mounted) return;
      setState(() {
        _pinnedArtUrl = pinned;
        _coverCandidates = items;
        _listenCount = hist.length;
      });
    } catch (_) {
    } finally {
      _loadingCovers = false;
    }
  }

  Future<void> _loadPlaybackState() async {
    if (_loadingPlayback) return;
    _loadingPlayback = true;
    try {
      final kbps = await getSetting(key: 'stream_kbps');
      final fade = await getSetting(key: 'audio_fade');
      final norm = await getSetting(key: 'audio_norm_loudness');
      final wasapiSaved = await getSetting(key: 'win_audio_device');
      List<String> devices = const [];
      if (_isDesktopNative) {
        try {
          devices = await winAudioListDevices();
        } catch (_) {}
      }
      _playbackLoaded = true;
      if (!mounted) return;
      setState(() {
        if (kbps != null && kbps.isNotEmpty) {
          _streamKbps = normalizeDesktopStreamKbps(kbps);
        }
        if (kbps == '128') {
          unawaited(
            setSetting(key: 'stream_kbps', value: '160').catchError((_) {}),
          );
          unawaited(setStreamQuality(maxKbps: 160).catchError((_) {}));
        }
        if (fade != null) {
          _fadeSec = int.tryParse(fade) ?? _fadeSec;
        } else {
          final a = _safeAudio();
          if (a != null) _fadeSec = a.fadeSec;
        }
        if (norm != null) {
          _normLoudness = norm != '0';
        } else {
          final a = _safeAudio();
          if (a != null) _normLoudness = a.normLoudness;
        }
        _wasapiDevices = devices;
        _selectedWasapiDevice =
            (wasapiSaved != null && wasapiSaved.isNotEmpty) ? wasapiSaved : null;
      });
    } catch (_) {
    } finally {
      _loadingPlayback = false;
    }
  }

  Future<void> _loadStorageState() async {
    if (_loadingStorage) return;
    if (mounted) setState(() => _loadingStorage = true);
    try {
      final (cCount, cMb) = await cacheSize();
      final (dCount, dMb) = await downloadsSize();
      final limStr = await getSetting(key: 'cache_limit_mb');
      final sh = await searchHistory();
      int nextListenCount = _listenCount;
      if (!_listenCountLoaded) {
        final lh = await listenHistory();
        nextListenCount = lh.length;
        _listenCountLoaded = true;
      }
      _storageLoaded = true;
      if (!mounted) return;
      setState(() {
        _cacheCount = cCount;
        _cacheMb = cMb;
        _downloadsCount = dCount;
        _downloadsMb = dMb;
        _cacheLimitMb = int.tryParse(limStr ?? '') ?? 2048;
        _searchCount = sh.length;
        _listenCount = nextListenCount;
      });
    } catch (_) {
    } finally {
      if (mounted) setState(() => _loadingStorage = false);
    }
  }

  Future<void> _loadAppVersion() async {
    try {
      final info = await PackageInfo.fromPlatform();
      if (!mounted) return;
      setState(() {
        _versionLabel = 'Poly Music ${info.version} (${info.buildNumber})';
      });
      if (_inWidgetTest) return;
      unawaited(
        AppUpdater.instance.checkForUpdates(
          silent: true,
          allowBackgroundDownload: autoUpdateOn.value,
        ),
      );
    } catch (_) {}
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text(msg),
          behavior: SnackBarBehavior.floating,
          width: 360,
        ),
      );
  }

  void _setInterfaceSubView(_InterfaceSubView next) {
    if (_interfaceSubView == next) return;
    tick();
    setState(() => _interfaceSubView = next);
    if (_scrollCtrl.hasClients) {
      _scrollCtrl.jumpTo(0);
    }
  }

  Future<void> _saveAccent(String id) async {
    // Keep the active theme preset intact — recolor THIS theme instead of
    // discarding its surface architecture / plasma shader.
    themeAccent.value = id;
    try {
      await setSetting(key: 'ui_accent', value: id);
    } catch (_) {}
    if (!_inWidgetTest) {
      unawaited(syncAccentToProfileTheme(id));
    }
    tick();
  }

  Future<void> _resetPresetAccent() async {
    final active = activeThemePreset();
    if (active == null) return;
    themeAccent.value = active.accentHex;
    try {
      await setSetting(key: 'ui_accent', value: active.accentHex);
    } catch (_) {}
    if (!_inWidgetTest) {
      unawaited(syncAccentToProfileTheme(active.accentHex));
    }
    tick();
  }

  Future<void> _openCustomAccentDialog() async {
    final initial = resolveAccentColor(themeAccent.value);
    final res = await showDialog<Color>(
      context: context,
      builder: (_) => _DesktopColorPickerDialog(
        title: tr('Свой акцентный цвет'),
        initialColor: initial,
      ),
    );
    if (res != null) {
      await _saveAccent(colorToHex(res));
    }
  }

  Future<void> _openCustomBgColorDialog() async {
    final g = appGradient.value;
    final initial = g.color ?? gradientColors.first;
    final res = await showDialog<Color>(
      context: context,
      builder: (_) => _DesktopColorPickerDialog(
        title: tr('Свой цвет фона'),
        initialColor: initial,
      ),
    );
    if (res != null) {
      await saveAppGradient(g.copyWith(mode: 'color', color: res));
      tick();
    }
  }

  Future<void> _setGradientMode(String mode) async {
    final cur = appGradient.value;
    if (mode == 'off') {
      await saveAppGradient(cur.copyWith(mode: 'off'));
      tick();
      return;
    }
    if (mode == 'color') {
      await saveAppGradient(
        cur.copyWith(mode: 'color', color: cur.color ?? gradientColors.first),
      );
      tick();
      return;
    }
    var nextArt = cur.art;
    if (mode == 'pinned') {
      nextArt = _pinnedArtUrl ?? await resolvePinnedShowcaseArt() ?? nextArt;
    }
    if ((nextArt == null || !nextArt.startsWith('https://')) &&
        _coverCandidates.isNotEmpty) {
      for (final t in _coverCandidates) {
        if (t.artwork?.startsWith('https://') ?? false) {
          nextArt = t.artwork;
          break;
        }
      }
    }
    await saveAppGradient(cur.copyWith(mode: mode, art: nextArt));
    tick();
  }

  Future<void> _openKeybindsDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => DesktopKeybindsDialog(
        onQuitApp: _isDesktopNative
            ? () async {
                Navigator.of(ctx).pop();
                await WinPlatformService.instance.quitApp();
              }
            : null,
      ),
    );
  }

  Future<void> _openWaveBansDialog() async {
    await showHiddenWaveItemsDialog(context, desktop: true);
  }

  Future<void> _openWasapiDialog() async {
    if (!_isDesktopNative) return;
    final dialogTitle = _outputDeviceLabel;
    await _loadPlaybackState();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (_) => _DesktopWasapiDialog(
        title: dialogTitle,
        devices: _wasapiDevices,
        selectedName: _selectedWasapiDevice,
        onSelect: (name) async {
          try {
            await winAudioSetDevice(name: name);
            await setSetting(key: 'win_audio_device', value: name ?? '');
            if (!mounted) return;
            setState(() => _selectedWasapiDevice = name);
            _snack(
              '${tr('Вывод звука')}: ${name ?? tr('Системное по умолчанию')}',
            );
          } catch (e) {
            _snack('${tr('Ошибка')}: $e');
          }
        },
      ),
    );
  }

  Future<void> _openPrivacyDialog() async {
    await showDialog<void>(
      context: context,
      builder: (_) => const _DesktopPrivacyDialog(),
    );
  }

  Future<void> _openFriendsDialog() async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => _DesktopFriendsDialog(
        onOpenUser: (handle) {
          Navigator.of(ctx).pop();
          widget.nav.openUserProfileView(handle);
        },
      ),
    );
  }

  Future<void> _clearCacheConfirmed() async {
    final ok = await showPolyConfirmDialog(
      context,
      title: tr('Очистить кэш аудио?'),
      message: tr('Сохранённые фрагменты треков будут удалены.'),
      yesLabel: tr('Очистить'),
      isDanger: true,
    );
    if (!ok) return;
    try {
      await clearCache();
      _safeAudio()?.onPrefetchPolicyChanged(invalidateCache: true);
      await _loadStorageState();
      _snack(tr('Кэш очищен'));
    } catch (e) {
      _snack('${tr('Ошибка')}: $e');
    }
  }

  Future<void> _clearDownloadsConfirmed() async {
    final ok = await showPolyConfirmDialog(
      context,
      title: tr('Удалить все скачанные треки?'),
      message: tr('Офлайн-копии треков будут удалены с диска.'),
      yesLabel: tr('Удалить'),
      isDanger: true,
    );
    if (!ok) return;
    try {
      await clearDownloads();
      await clearOfflineIndex();
      await clearMusicFolder();
      await setSetting(key: 'flutter_downloads_v1', value: '');
      OfflineManager.instance.resetForAccountSwitch();
      await _loadStorageState();
      _snack(tr('Скачанные треки удалены'));
    } catch (e) {
      _snack('${tr('Ошибка')}: $e');
    }
  }

  Future<void> _clearListenHistoryConfirmed() async {
    final ok = await showPolyConfirmDialog(
      context,
      title: tr('Очистить историю прослушиваний?'),
      message: tr('Локальный список недавно прослушанных треков будет очищен.'),
      yesLabel: tr('Очистить'),
      isDanger: true,
    );
    if (!ok) return;
    try {
      await clearHistory();
      if (mounted) setState(() => _listenCount = 0);
      _snack(tr('История прослушиваний очищена'));
    } catch (e) {
      _snack('${tr('Ошибка')}: $e');
    }
  }

  Future<void> _clearSearchHistoryConfirmed() async {
    final ok = await showPolyConfirmDialog(
      context,
      title: tr('Очистить историю поиска?'),
      message: tr('Все недавние поисковые запросы будут удалены.'),
      yesLabel: tr('Очистить'),
      isDanger: true,
    );
    if (!ok) return;
    try {
      final list = await searchHistory();
      for (final q in list) {
        await forgetSearch(query: q);
      }
      await _loadStorageState();
      _snack(tr('История поиска очищена'));
    } catch (e) {
      _snack('${tr('Ошибка')}: $e');
    }
  }

  Future<void> _checkUpdates() async {
    if (_inWidgetTest) return;
    await AppUpdater.instance.checkForUpdates(
      silent: false,
      allowBackgroundDownload: false,
    );
  }

  void _rebuildWaveIfPlaying() {
    final a = _safeAudio();
    if (a != null && a.isWave) {
      unawaited(a.rebuildWaveQueue(smartWave).catchError((_) {}));
    }
  }

  void _applyQuickPreset(String presetId) {
    final p = presetById(presetId);
    if (p == null) return;
    tick();
    themePreset.value = p.id;
    themeAccent.value = p.accentHex;
    if (p.id == flowDarkPresetId || p.id == flowLightPresetId) {
      if (appGradient.value.mode != 'off' || appGradient.value.vivid) {
        unawaited(
          saveAppGradient(
            appGradient.value.copyWith(mode: 'off', vivid: false),
          ),
        );
      }
    }
    if (!_inWidgetTest) {
      unawaited(setSetting(key: 'ui_theme_preset', value: p.id));
      unawaited(setSetting(key: 'ui_accent', value: p.accentHex));
      unawaited(syncAccentToProfileTheme(p.accentHex));
    }
  }

  Widget _buildHeaderUpdateButton(bool isDark) {
    return ListenableBuilder(
      listenable: AppUpdater.instance,
      builder: (context, _) {
        final u = AppUpdater.instance;
        final rel = u.available;
        final busy = u.stage == UpdateStage.checking ||
            u.stage == UpdateStage.downloading ||
            u.stage == UpdateStage.verifying ||
            u.stage == UpdateStage.installing;
        if (u.isReadyToRestart) {
          return PolySettingsButton(
            label: tr('Перезапустить'),
            primary: true,
            onPressed: () => unawaited(u.relaunchUpdatedApp()),
          );
        }
        if (rel != null) {
          return PolySettingsButton(
            label: u.isReadyToInstall
                ? tr('Установить')
                : '${tr('Обновить')} ${rel.versionName}',
            primary: true,
            onPressed: () =>
                unawaited(u.downloadAndApply(rel, background: false)),
          );
        }
        return PolySettingsButton(
          label: busy ? tr('Проверка…') : tr('Проверить обновления'),
          leading: busy
              ? const SizedBox(
                  width: 14,
                  height: 14,
                  child: PolyLiquidLoader(strokeWidth: 2),
                )
              : Container(
                  width: 6,
                  height: 6,
                  decoration: const BoxDecoration(
                    color: Color(0xFF7FDCA4),
                    shape: BoxShape.circle,
                  ),
                ),
          onPressed: busy ? null : _checkUpdates,
        );
      },
    );
  }

  void _openSettingsSearch() {
    tick();
    if (!_searchOpen) {
      setState(() => _searchOpen = true);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocus.requestFocus();
    });
  }

  void _closeSettingsSearch() {
    if (!_searchOpen && _searchQuery.isEmpty) return;
    tick();
    _searchCtrl.clear();
    _searchFocus.unfocus();
    setState(() {
      _searchOpen = false;
      _searchQuery = '';
    });
  }

  List<_SettingsSearchItem> _buildSettingsSearchIndex() {
    return [
      _SettingsSearchItem(
        title: tr('Тема оформления'),
        subtitle: tr('Тёмная OLED, светлая бумага и стиль интерфейса'),
        tab: 0,
        tabLabel: tr('Оформление'),
        icon: PolyIconKind.palette,
        keywords: 'тема темная светлая dark light oled бумага внешний вид дизайн',
      ),
      _SettingsSearchItem(
        title: tr('Стиль прогресс-бара'),
        subtitle: tr('Полоса, Волна, Машинка, Уточка, Nyan, Космос'),
        tab: 0,
        tabLabel: tr('Оформление'),
        icon: PolyIconKind.pbLine,
        keywords: 'прогресс бар полоса волна машинка уточка nyan космос ползунок плеер',
      ),
      _SettingsSearchItem(
        title: tr('Новогодний снег'),
        subtitle: tr('Мягкий снегопад поверх интерфейса'),
        tab: 0,
        tabLabel: tr('Оформление'),
        icon: PolyIconKind.snow,
        keywords: 'снег снегопад зима новый год эффекты падает',
      ),
      _SettingsSearchItem(
        title: tr('Качество анимаций'),
        subtitle: tr('Плавно, упрощённо или выключить анимации'),
        tab: 0,
        tabLabel: tr('Оформление'),
        icon: PolyIconKind.flame,
        keywords: 'анимации плавность производительность fps лаги упрощенные',
      ),
      _SettingsSearchItem(
        title: tr('Пауза анимаций'),
        subtitle: tr('Когда останавливать фоновую графику'),
        tab: 0,
        tabLabel: tr('Оформление'),
        icon: PolyIconKind.windowPause,
        keywords: 'пауза свернуто фон фокус неактивно экономия батарея cpu gpu',
      ),
      _SettingsSearchItem(
        title: tr('Масштаб интерфейса'),
        subtitle: tr('Размер элементов и текста на экране ПК'),
        tab: 0,
        tabLabel: tr('Оформление'),
        icon: PolyIconKind.zoom,
        keywords: 'масштаб зум zoom размер шрифт экран крупнее мельче',
      ),
      _SettingsSearchItem(
        title: tr('Язык интерфейса'),
        subtitle: tr('Выбор языка интерфейса'),
        tab: 0,
        tabLabel: tr('Оформление'),
        icon: PolyIconKind.globe,
        keywords:
            'язык language idioma langue sprache русский english español spanish português portuguese brasil portugal français french французский deutsch german немецкий перевод локализация',
      ),
      if (!isFlowSurfacePreset())
        _SettingsSearchItem(
          title: tr('Цвета и фон'),
          subtitle: tr('Акцентный цвет, обложка и градиент фона'),
          tab: 0,
          tabLabel: tr('Оформление'),
          icon: PolyIconKind.palette,
          subView: _InterfaceSubView.appearance,
          keywords: 'цвет акцент фон градиент обложка стекло палитра сброс',
        ),
      _SettingsSearchItem(
        title: tr('Библиотека тем'),
        subtitle: tr('Готовые пресеты Flow Surface и Lava Glass'),
        tab: 0,
        tabLabel: tr('Оформление'),
        icon: PolyIconKind.palette,
        subView: _InterfaceSubView.themeLibrary,
        keywords: 'пресеты темы библиотека flow lava glass',
      ),
      _SettingsSearchItem(
        title: tr('Горячие клавиши и трей'),
        subtitle: tr('Глобальные медиа-клавиши и сворачивание в трей'),
        tab: 0,
        tabLabel: tr('Оформление'),
        icon: PolyIconKind.keyboard,
        keywords: 'клавиши хоткеи shortcuts управление медиа трей закрытие окно',
      ),
      _SettingsSearchItem(
        title: tr('Эквалайзер'),
        subtitle: tr('Пресеты и полосы 100 Гц, 1 кГц, 8 кГц для звука'),
        tab: 1,
        tabLabel: tr('Звук'),
        icon: PolyIconKind.eq,
        keywords: 'эквалайзер eq бас вокал рок электроника частоты звук',
      ),
      _SettingsSearchItem(
        title: _outputDeviceLabel,
        subtitle: tr('Выбор наушников или колонок для вывода звука'),
        tab: 1,
        tabLabel: tr('Звук'),
        icon: PolyIconKind.speaker,
        keywords: 'устройство wasapi alsa pipewire наушники колонки вывод динамики звук',
      ),
      _SettingsSearchItem(
        title: tr('Качество звука'),
        subtitle: tr('Высокое, 160 или 64 кбит/с'),
        tab: 1,
        tabLabel: tr('Звук'),
        icon: PolyIconKind.quality,
        keywords: 'качество битрейт kbps трафик интернет звук аудио',
      ),
      _SettingsSearchItem(
        title: tr('Плавный переход'),
        subtitle: tr('Кроссфейд между треками без пауз'),
        tab: 1,
        tabLabel: tr('Звук'),
        icon: PolyIconKind.crossfade,
        keywords: 'кроссфейд crossfade переход секунды смешивание треков звук',
      ),
      _SettingsSearchItem(
        title: tr('Выравнивание громкости'),
        subtitle: tr('Одинаковый уровень звука между треками'),
        tab: 1,
        tabLabel: tr('Звук'),
        icon: PolyIconKind.normalize,
        keywords: 'громкость нормализация loudness тише громче звук выравнивание',
      ),
      _SettingsSearchItem(
        title: tr('Таймер сна'),
        subtitle: tr('Автоматическая пауза воспроизведения'),
        tab: 1,
        tabLabel: tr('Звук'),
        icon: PolyIconKind.moon,
        keywords: 'таймер сон sleep выключение минуты остановка',
      ),
      _SettingsSearchItem(
        title: tr('Настройки Моей волны'),
        subtitle: tr('Настроение, характер и обучение рекомендаций'),
        tab: 2,
        tabLabel: tr('Моя волна'),
        icon: PolyIconKind.wave,
        keywords: 'моя волна рекомендации вкус настроение алгоритм',
      ),
      _SettingsSearchItem(
        title: tr('Скрытые треки и артисты'),
        subtitle: tr('Список «Не предлагать» для Моей волны'),
        tab: 2,
        tabLabel: tr('Моя волна'),
        icon: PolyIconKind.eyeOff,
        keywords: 'не предлагать черный список скрытые бан блок исполнители волна',
      ),
      _SettingsSearchItem(
        title: tr('Режим инкогнито'),
        subtitle: tr('Не сохранять историю и не показывать статус друзьям'),
        tab: 3,
        tabLabel: tr('Приватность'),
        icon: PolyIconKind.shield,
        keywords: 'инкогнито приватность скрыть статус друзья не сохранять',
      ),
      _SettingsSearchItem(
        title: tr('Уведомления и аккаунт'),
        subtitle: tr('Активные сессии, безопасность и оповещения'),
        tab: 3,
        tabLabel: tr('Приватность'),
        icon: PolyIconKind.bell,
        keywords: 'уведомления аккаунт профиль пароль почта telegram выход сессии',
      ),
      _SettingsSearchItem(
        title: tr('Обновления приложения'),
        subtitle: tr('Проверка новых версий и автообновление'),
        tab: 4,
        tabLabel: tr('Данные и система'),
        icon: PolyIconKind.download,
        focusUpdates: true,
        keywords: 'обновление версия обновить автообновление бета апдейт скачать',
      ),
      if (_isDesktopNative)
        _SettingsSearchItem(
          title: tr('Статус в Discord'),
          subtitle: tr(
            'Показывать текущий трек и обложку в профиле Discord (Rich Presence)',
          ),
          tab: 4,
          tabLabel: tr('Данные и система'),
          icon: PolyIconKind.together,
          keywords: 'discord дискорд статус rpc rich presence пауза активность профиль',
        ),
      _SettingsSearchItem(
        title: tr('Кэш и лимит памяти'),
        subtitle: tr('Сколько места на диске занимает кэш треков'),
        tab: 4,
        tabLabel: tr('Данные и система'),
        icon: PolyIconKind.cache,
        keywords: 'кэш cache память место диск очистить гигабайт хранилище',
      ),
      if (!kIsWeb)
        _SettingsSearchItem(
          title: tr('Предзагрузка следующего трека'),
          subtitle: tr('Кэширует следующий трек на диск для старта без задержек'),
          tab: 4,
          tabLabel: tr('Данные и система'),
          icon: PolyIconKind.cache,
          keywords: 'предзагрузка prefetch кэш cache wifi следующий трек буфер',
        ),
      _SettingsSearchItem(
        title: tr('Скачанная музыка и папка'),
        subtitle: tr('Офлайн-треки и локальная музыка с ПК'),
        tab: 4,
        tabLabel: tr('Данные и система'),
        icon: PolyIconKind.database,
        keywords: 'скачанные офлайн offline загрузки папка локальные файлы mp3',
      ),
      _SettingsSearchItem(
        title: tr('Автоскачивание'),
        subtitle: tr('Автоматическая загрузка треков в Любимом и плейлистах'),
        tab: 4,
        tabLabel: tr('Данные и система'),
        icon: PolyIconKind.download,
        keywords: 'автоскачивание авто офлайн любимое плейлисты wifi скачать',
      ),
      _SettingsSearchItem(
        title: tr('Перенос музыки'),
        subtitle: tr('Импорт плейлистов из VK, Яндекс, Spotify, YouTube'),
        tab: 4,
        tabLabel: tr('Данные и система'),
        icon: PolyIconKind.importIcon,
        openImportDialog: true,
        keywords: 'перенос импорт vk яндекс spotify youtube soundcloud плейлисты',
      ),
      _SettingsSearchItem(
        title: tr('История прослушиваний и поиска'),
        subtitle: tr('Просмотр и очистка локальной истории'),
        tab: 4,
        tabLabel: tr('Данные и система'),
        icon: PolyIconKind.clock,
        keywords: 'история очистить поиск статистика прослушивания',
      ),
      _SettingsSearchItem(
        title: tr('Обратная связь и поддержка'),
        subtitle: tr('Сообщить о баге, предложить идею или открыть обращения'),
        tab: 4,
        tabLabel: tr('Данные и система'),
        icon: PolyIconKind.feedback,
        focusFeedback: true,
        keywords: 'поддержка обратная связь баг идея помощь сообщить отзыв',
      ),
    ];
  }

  void _activateSearchItem(_SettingsSearchItem item) {
    tick();
    _searchCtrl.clear();
    _searchFocus.unfocus();
    setState(() {
      _searchOpen = false;
      _searchQuery = '';
      _tab = item.tab;
      _interfaceSubView = item.subView ?? _InterfaceSubView.root;
    });
    widget.nav.settingsTab = item.tab;
    _ensureTabLoaded(item.tab);
    if (item.tab == 4 && _storageLoaded && !_inWidgetTest) {
      unawaited(_loadStorageState());
    }
    if (item.focusUpdates) {
      _focusUpdateSection();
    } else if (item.focusFeedback) {
      _focusFeedbackSection();
    } else if (item.openImportDialog) {
      unawaited(openImport(context));
    } else if (_scrollCtrl.hasClients) {
      _scrollCtrl.jumpTo(0);
    }
  }

  Widget _highlightMatch(
    String text,
    String query, {
    required TextStyle baseStyle,
    required Color highlightBg,
    required Color highlightFg,
  }) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) {
      return Text(
        text,
        style: baseStyle,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      );
    }
    final lower = text.toLowerCase();
    final idx = lower.indexOf(q);
    if (idx < 0) {
      return Text(
        text,
        style: baseStyle,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      );
    }
    return Text.rich(
      TextSpan(
        style: baseStyle,
        children: [
          if (idx > 0) TextSpan(text: text.substring(0, idx)),
          TextSpan(
            text: text.substring(idx, idx + q.length),
            style: baseStyle.copyWith(
              color: highlightFg,
              backgroundColor: highlightBg,
              fontWeight: FontWeight.w700,
            ),
          ),
          if (idx + q.length < text.length)
            TextSpan(text: text.substring(idx + q.length)),
        ],
      ),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    );
  }

  Widget _buildSearchResults({
    required bool isDark,
    required Color ink,
    required Color ink2,
    required Color ink3,
    required Color hairline,
  }) {
    final q = _searchQuery.trim().toLowerCase();
    final tokens = q.split(RegExp(r'\s+')).where((s) => s.isNotEmpty).toList();
    final all = _buildSettingsSearchIndex();
    final matches = all.where((it) {
      final hay =
          '${it.title} ${it.subtitle} ${it.tabLabel} ${it.keywords}'.toLowerCase();
      return tokens.every((tok) => hay.contains(tok));
    }).toList();

    if (matches.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 42),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              PolyMinimalIcon(PolyIconKind.search, size: 26, color: ink3),
              const SizedBox(height: 10),
              Text(
                tr('Ничего не нашлось'),
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                  color: ink2,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                tr('Попробуй другое слово — например «снег», «звук» или «кэш»'),
                style: TextStyle(fontSize: 12.2, color: ink3),
              ),
            ],
          ),
        ),
      );
    }

    final hlBg = ink.withValues(alpha: isDark ? 0.16 : 0.12);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Text(
            '${tr('Найдено').toUpperCase()}: ${matches.length}',
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w700,
              letterSpacing: 1.3,
              color: ink3,
            ),
          ),
        ),
        for (var i = 0; i < matches.length; i++) ...[
          if (i > 0) Container(height: 1, color: hairline),
          _SettingsSearchResultRow(
            item: matches[i],
            isDark: isDark,
            ink: ink,
            ink2: ink2,
            titleWidget: _highlightMatch(
              matches[i].title,
              q,
              baseStyle: TextStyle(
                fontSize: 13.8,
                fontWeight: FontWeight.w600,
                color: ink,
              ),
              highlightBg: hlBg,
              highlightFg: ink,
            ),
            subtitleWidget: _highlightMatch(
              matches[i].subtitle,
              q,
              baseStyle: TextStyle(fontSize: 12.2, color: ink2),
              highlightBg: hlBg,
              highlightFg: ink,
            ),
            onTap: () => _activateSearchItem(matches[i]),
          ),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.58);
    final ink3 = ink.withValues(alpha: isDark ? 0.34 : 0.40);
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.11);

    final tabs = [
      (label: tr('Оформление'), icon: PolyIconKind.palette),
      (label: tr('Звук'), icon: PolyIconKind.volume),
      (label: tr('Моя волна'), icon: PolyIconKind.wave),
      (label: tr('Приватность'), icon: PolyIconKind.shield),
      (label: tr('Данные и система'), icon: PolyIconKind.database),
    ];

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.keyF, control: true):
            _openSettingsSearch,
        if (_searchOpen)
          const SingleActivator(LogicalKeyboardKey.escape):
              _closeSettingsSearch,
      },
      child: LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth.isFinite ? constraints.maxWidth : 1000.0;
        final hPad = (w * 0.032).clamp(20.0, 48.0);
        return SingleChildScrollView(
          controller: _scrollCtrl,
          padding: EdgeInsets.fromLTRB(hPad, 24, hPad, 44),
          child: ValueListenableBuilder<String>(
            valueListenable: appLang,
            builder: (_, _, _) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: FlowTextVeil(
                        padX: 24,
                        padY: 12,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              _versionLabel.toUpperCase(),
                              style: TextStyle(
                                fontSize: 10,
                                fontWeight: FontWeight.w600,
                                letterSpacing: 1.4,
                                color: ink3,
                              ),
                            ),
                            const SizedBox(height: 3),
                            Text(
                              tr('Настройки'),
                              style: TextStyle(
                                fontSize: 28,
                                fontWeight: FontWeight.w800,
                                letterSpacing: -0.6,
                                color: ink,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Tooltip(
                      message: tr('Поиск по настройкам (Ctrl+F)'),
                      child: Material(
                        color: _searchOpen
                            ? ink.withValues(alpha: isDark ? 0.14 : 0.10)
                            : ink.withValues(alpha: isDark ? 0.055 : 0.045),
                        shape: CircleBorder(
                          side: BorderSide(
                            color: ink.withValues(
                              alpha: _searchOpen ? 0.28 : 0.12,
                            ),
                            width: 1,
                          ),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: _searchOpen
                              ? _closeSettingsSearch
                              : _openSettingsSearch,
                          child: SizedBox.square(
                            dimension: 32,
                            child: Center(
                              child: PolyMinimalIcon(
                                PolyIconKind.search,
                                size: 15,
                                color: ink.withValues(
                                  alpha: _searchOpen ? 0.96 : 0.78,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    _buildHeaderUpdateButton(isDark),
                  ],
                ),
                AnimatedSize(
                  duration: const Duration(milliseconds: 180),
                  curve: Curves.easeOutCubic,
                  alignment: Alignment.topCenter,
                  child: !_searchOpen
                      ? const SizedBox.shrink()
                      : Padding(
                          padding: const EdgeInsets.only(top: 16),
                          child: Container(
                            height: 40,
                            padding: const EdgeInsets.only(left: 13, right: 8),
                            decoration: BoxDecoration(
                              color: isDark
                                  ? Colors.white.withValues(alpha: 0.042)
                                  : Colors.white,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: ink.withValues(alpha: 0.22),
                                width: 1,
                              ),
                            ),
                            child: Row(
                              children: [
                                PolyMinimalIcon(
                                  PolyIconKind.search,
                                  size: 15,
                                  color: ink2,
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: TextField(
                                    controller: _searchCtrl,
                                    focusNode: _searchFocus,
                                    onChanged: (v) =>
                                        setState(() => _searchQuery = v),
                                    style: TextStyle(
                                      fontSize: 13.4,
                                      color: ink,
                                    ),
                                    decoration: InputDecoration(
                                      isDense: true,
                                      border: InputBorder.none,
                                      contentPadding: EdgeInsets.zero,
                                      hintText: tr('Поиск по настройкам…'),
                                      hintStyle: TextStyle(
                                        fontSize: 13.4,
                                        color: ink3,
                                      ),
                                    ),
                                  ),
                                ),
                                MouseRegion(
                                  cursor: SystemMouseCursors.click,
                                  child: GestureDetector(
                                    onTap: _closeSettingsSearch,
                                    child: Container(
                                      width: 24,
                                      height: 24,
                                      decoration: BoxDecoration(
                                        color: ink.withValues(alpha: 0.08),
                                        shape: BoxShape.circle,
                                      ),
                                      alignment: Alignment.center,
                                      child: Icon(
                                        Icons.close_rounded,
                                        size: 14,
                                        color: ink2,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                ),
                const SizedBox(height: 20),
                if (_searchQuery.trim().isNotEmpty)
                  _buildSearchResults(
                    isDark: isDark,
                    ink: ink,
                    ink2: ink2,
                    ink3: ink3,
                    hairline: hairline,
                  )
                else ...[
                // Architectural underline tab bar
                Container(
                  decoration: BoxDecoration(
                    border: Border(bottom: BorderSide(color: hairline, width: 1)),
                  ),
                  child: SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: Row(
                      children: [
                        for (var i = 0; i < tabs.length; i++) ...[
                          if (i > 0) const SizedBox(width: 26),
                          MouseRegion(
                            cursor: SystemMouseCursors.click,
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () {
                                if (_tab == i) {
                                  if (i == 0 &&
                                      _interfaceSubView !=
                                          _InterfaceSubView.root) {
                                    _setInterfaceSubView(
                                      _InterfaceSubView.root,
                                    );
                                  }
                                  return;
                                }
                                tick();
                                widget.nav.settingsTab = i;
                                setState(() {
                                  _tab = i;
                                  if (i != 0) {
                                    _interfaceSubView = _InterfaceSubView.root;
                                  }
                                });
                                _ensureTabLoaded(i);
                                if (i == 4 && _storageLoaded && !_inWidgetTest) {
                                  unawaited(_loadStorageState());
                                }
                              },
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 160),
                                padding: const EdgeInsets.only(bottom: 11),
                                decoration: BoxDecoration(
                                  border: Border(
                                    bottom: BorderSide(
                                      color: _tab == i
                                          ? ink
                                          : Colors.transparent,
                                      width: 2,
                                    ),
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    PolyMinimalIcon(
                                      tabs[i].icon,
                                      size: 16,
                                      color: _tab == i ? ink : ink2,
                                      active: _tab == i,
                                    ),
                                    const SizedBox(width: 7),
                                    Text(
                                      tabs[i].label,
                                      style: TextStyle(
                                        fontSize: 13.4,
                                        fontWeight: _tab == i
                                            ? FontWeight.w700
                                            : FontWeight.w500,
                                        color: _tab == i ? ink : ink2,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 24),
                DesktopHorizontalTabTransition(
                  tabIndex: _tab,
                  slidePx: 20.0,
                  child: KeyedSubtree(
                    key: ValueKey<int>(_tab),
                    child: switch (_tab) {
                      0 => _buildInterfaceTab(cs),
                      1 => _buildPlaybackTab(cs),
                      2 => _buildWaveTab(cs),
                      3 => _buildPrivacyTab(cs),
                      _ => _buildStorageTab(cs),
                    },
                  ),
                ),
                ],
              ],
            ),
          ),
        );
      },
    ),
    );
  }

  Widget _buildSubPageHeader(
    ColorScheme cs, {
    required String backLabel,
    required String title,
    String? subtitle,
    required VoidCallback onBack,
    Widget? trailing,
  }) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? Colors.white : const Color(0xFF101012);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Material(
              color: ink.withValues(alpha: isDark ? 0.055 : 0.045),
              shape: StadiumBorder(
                side: BorderSide(color: ink.withValues(alpha: 0.11), width: 1),
              ),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: onBack,
                hoverColor: ink.withValues(alpha: 0.08),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(10, 6, 13, 6),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.arrow_back_rounded,
                        size: 15,
                        color: ink.withValues(alpha: 0.80),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        backLabel,
                        style: TextStyle(
                          fontSize: 12.2,
                          fontWeight: FontWeight.w500,
                          color: ink.withValues(alpha: 0.84),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (trailing != null) ...[
              const Spacer(),
              trailing,
            ],
          ],
        ),
        const SizedBox(height: 14),
        Text(
          title,
          style: TextStyle(
            fontSize: 23,
            fontWeight: FontWeight.w800,
            letterSpacing: -0.45,
            color: ink,
          ),
        ),
        if (subtitle != null) ...[
          const SizedBox(height: 3),
          Text(
            subtitle,
            style: TextStyle(
              fontSize: 12.8,
              color: ink.withValues(alpha: 0.50),
            ),
          ),
        ],
      ],
    );
  }

  Future<void> _resetAllAppearance() async {
    await _resetPresetAccent();
    final g = appGradient.value;
    if (g.mode != 'off' || g.vivid) {
      await saveAppGradient(g.copyWith(mode: 'off', vivid: false));
    }
    tick();
    _snack(tr('Оформление сброшено'));
  }

  Widget _buildThemeLibraryLauncherCard(ColorScheme cs) {
    return ListenableBuilder(
      listenable: Listenable.merge([themePreset, themeAccent]),
      builder: (context, _) {
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
        final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.58);
        final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.11);
        final active =
            activeThemePreset() ?? presetById(defaultThemePresetId)!;
        return Container(
          key: const Key('desktop_theme_library_entry_card'),
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(color: hairline, width: 1),
              bottom: BorderSide(color: hairline, width: 1),
            ),
          ),
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              hoverColor: ink.withValues(alpha: isDark ? 0.04 : 0.03),
              onTap: () => _setInterfaceSubView(_InterfaceSubView.themeLibrary),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 14),
                child: Row(
                  children: [
                    SizedBox(
                      width: 24,
                      child: Center(
                        child: PolyMinimalIcon(
                          PolyIconKind.palette,
                          size: 17.5,
                          color: ink2,
                        ),
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            tr('Библиотека тем'),
                            style: TextStyle(
                              fontSize: 14.2,
                              fontWeight: FontWeight.w600,
                              color: ink,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            '${active.name} · ${tr(active.subtitle)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12.2, color: ink2),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    Container(
                      height: 30,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      decoration: BoxDecoration(
                        color: ink.withValues(alpha: isDark ? 0.055 : 0.045),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: ink.withValues(alpha: 0.12),
                          width: 1,
                        ),
                      ),
                      alignment: Alignment.center,
                      child: Text(
                        '${polyThemePresets.length} ${tr('тем')} →',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: ink.withValues(alpha: 0.88),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildSwatchSquare({
    required Color color,
    required bool selected,
    required bool isDark,
    required VoidCallback onTap,
    String? tooltip,
  }) {
    final ink = isDark ? Colors.white : const Color(0xFF101012);
    final box = MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          width: 24,
          height: 24,
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(7),
            border: Border.all(
              color: selected ? ink : Colors.transparent,
              width: 1.6,
            ),
          ),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.circular(4.5),
              border: Border.all(
                color: ink.withValues(alpha: 0.16),
                width: 0.8,
              ),
            ),
          ),
        ),
      ),
    );
    return tooltip != null ? Tooltip(message: tooltip, child: box) : box;
  }

  Widget _buildSwatchToolBtn({
    required bool isDark,
    required String tooltip,
    required Widget child,
    required VoidCallback onTap,
  }) {
    final ink = isDark ? Colors.white : const Color(0xFF101012);
    return Tooltip(
      message: tooltip,
      child: Material(
        color: ink.withValues(alpha: isDark ? 0.055 : 0.045),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(7),
          side: BorderSide(color: ink.withValues(alpha: 0.12), width: 1),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: SizedBox.square(
            dimension: 26,
            child: Center(child: child),
          ),
        ),
      ),
    );
  }

  Widget _buildAppearanceSubPage(ColorScheme cs) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.58);
    return ValueListenableBuilder<String>(
      valueListenable: themePreset,
      builder: (context, _, _) {
        final flowMode = isFlowSurfacePreset();
        return Column(
          key: const ValueKey('interface_sub_appearance'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildSubPageHeader(
              cs,
              backLabel: tr('Оформление'),
              title: tr('Цвета и фон'),
              subtitle: tr('Стиль темы, акцентный цвет и фоновая подсветка'),
              onBack: () => _setInterfaceSubView(_InterfaceSubView.root),
              trailing: flowMode
                  ? null
                  : Material(
                      color: ink.withValues(alpha: isDark ? 0.055 : 0.045),
                      shape: StadiumBorder(
                        side: BorderSide(
                          color: ink.withValues(alpha: 0.12),
                          width: 1,
                        ),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: _resetAllAppearance,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.restart_alt_rounded,
                                size: 14.5,
                                color: ink.withValues(alpha: 0.84),
                              ),
                              const SizedBox(width: 5),
                              Text(
                                tr('Сбросить'),
                                style: TextStyle(
                                  fontSize: 12.2,
                                  fontWeight: FontWeight.w500,
                                  color: ink.withValues(alpha: 0.88),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
            ),
            const SizedBox(height: 18),
            _buildThemeLibraryLauncherCard(cs),
            if (!flowMode) ...[
              const SizedBox(height: 22),
              _SettingsSection(
                title: tr('Цветокор темы'),
                children: [
                  ListenableBuilder(
                    listenable: Listenable.merge([themePreset, themeAccent]),
                    builder: (_, _) {
                      final currentAccent = themeAccent.value;
                      final active = activeThemePreset();
                      final override = activePresetAccentOverride();
                      final activeName = _accentNames[currentAccent] != null
                          ? tr(_accentNames[currentAccent]!)
                          : (override != null
                              ? currentAccent
                              : tr('Родной цвет'));
                      final subtitleText = active != null
                          ? '$activeName · ${tr('Меняет цвет темы, сохраняя её стиль')}'
                          : activeName;
                      return _SettingsRow(
                        icon: Icons.color_lens_rounded,
                        minimalIcon: PolyIconKind.palette,
                        iconColor: ink2,
                        title: tr('Акцентный цвет'),
                        subtitle: subtitleText,
                        below: Padding(
                          padding: const EdgeInsets.only(top: 10),
                          child: Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              for (final entry in accents.entries)
                                _buildSwatchSquare(
                                  color: entry.value,
                                  selected: currentAccent == entry.key,
                                  isDark: isDark,
                                  tooltip: tr(
                                    _accentNames[entry.key] ?? entry.key,
                                  ),
                                  onTap: () => _saveAccent(entry.key),
                                ),
                              Container(
                                width: 1,
                                height: 18,
                                margin:
                                    const EdgeInsets.symmetric(horizontal: 2),
                                color: ink.withValues(alpha: 0.14),
                              ),
                              _buildSwatchToolBtn(
                                isDark: isDark,
                                tooltip: tr('Пипетка'),
                                onTap: () async {
                                  try {
                                    final picked =
                                        await openScreenOrImagePipette(
                                      context,
                                      initial:
                                          resolveAccentColor(currentAccent),
                                    );
                                    if (picked != null && mounted) {
                                      await _saveAccent(colorToHex(picked));
                                    }
                                  } catch (_) {}
                                },
                                child: Icon(
                                  Icons.colorize_rounded,
                                  size: 14,
                                  color: ink.withValues(alpha: 0.80),
                                ),
                              ),
                              _buildSwatchToolBtn(
                                isDark: isDark,
                                tooltip: tr('Свой цвет'),
                                onTap: _openCustomAccentDialog,
                                child: Text(
                                  '#',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w700,
                                    color: ink.withValues(alpha: 0.82),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                  ValueListenableBuilder<AppGradient>(
                    valueListenable: appGradient,
                    builder: (_, grad, _) {
                      final activeBgColor = grad.color ?? gradientColors.first;
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _SettingsRow(
                            icon: Icons.gradient_rounded,
                            minimalIcon: PolyIconKind.palette,
                            iconColor: ink2,
                            title: tr('Фон приложения и профиля'),
                            subtitle: tr(
                              'Единая матовая тема по умолчанию или мягкая подсветка фона',
                            ),
                            trailing: PolySettingsDropdown<String>(
                              value: grad.mode,
                              minMenuWidth: 150,
                              options: [
                                PolyDropdownOption(
                                  value: 'off',
                                  label: tr('Выкл'),
                                ),
                                PolyDropdownOption(
                                  value: 'color',
                                  label: tr('Цвет'),
                                ),
                                PolyDropdownOption(
                                  value: 'pinned',
                                  label: tr('Витрина'),
                                ),
                                PolyDropdownOption(
                                  value: 'track',
                                  label: tr('От трека'),
                                ),
                              ],
                              onChanged: _setGradientMode,
                            ),
                            below: grad.mode == 'pinned'
                                ? Padding(
                                    padding: const EdgeInsets.only(top: 12),
                                    child: _ShowcaseArtStrip(
                                      tracks: _coverCandidates,
                                      selectedArt: grad.art ?? _pinnedArtUrl,
                                      onSelect: (url) async {
                                        try {
                                          await saveAppGradient(
                                            grad.copyWith(
                                              mode: 'pinned',
                                              art: url,
                                            ),
                                          );
                                          tick();
                                        } catch (_) {}
                                      },
                                    ),
                                  )
                                : grad.mode == 'color'
                                    ? Padding(
                                        padding: const EdgeInsets.only(top: 10),
                                        child: Wrap(
                                          spacing: 8,
                                          runSpacing: 8,
                                          crossAxisAlignment:
                                              WrapCrossAlignment.center,
                                          children: [
                                            for (final c in gradientColors)
                                              _buildSwatchSquare(
                                                color: c,
                                                selected:
                                                    grad.color?.toARGB32() ==
                                                        c.toARGB32(),
                                                isDark: isDark,
                                                onTap: () async {
                                                  try {
                                                    await saveAppGradient(
                                                      grad.copyWith(
                                                        mode: 'color',
                                                        color: c,
                                                      ),
                                                    );
                                                    tick();
                                                  } catch (_) {}
                                                },
                                              ),
                                            Container(
                                              width: 1,
                                              height: 18,
                                              margin:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 2,
                                              ),
                                              color: ink.withValues(alpha: 0.14),
                                            ),
                                            _buildSwatchToolBtn(
                                              isDark: isDark,
                                              tooltip: tr('Пипетка'),
                                              onTap: () async {
                                                try {
                                                  final picked =
                                                      await openScreenOrImagePipette(
                                                    context,
                                                    initial: activeBgColor,
                                                  );
                                                  if (picked != null &&
                                                      mounted) {
                                                    await saveAppGradient(
                                                      grad.copyWith(
                                                        mode: 'color',
                                                        color: picked,
                                                      ),
                                                    );
                                                    tick();
                                                  }
                                                } catch (_) {}
                                              },
                                              child: Icon(
                                                Icons.colorize_rounded,
                                                size: 14,
                                                color:
                                                    ink.withValues(alpha: 0.80),
                                              ),
                                            ),
                                            _buildSwatchToolBtn(
                                              isDark: isDark,
                                              tooltip: tr('Свой цвет'),
                                              onTap: _openCustomBgColorDialog,
                                              child: Text(
                                                '#',
                                                style: TextStyle(
                                                  fontSize: 12.5,
                                                  fontWeight: FontWeight.w700,
                                                  color: ink.withValues(
                                                    alpha: 0.82,
                                                  ),
                                                ),
                                              ),
                                            ),
                                          ],
                                        ),
                                      )
                                    : null,
                          ),
                          _SettingsRow(
                            icon: Icons.auto_awesome_rounded,
                            minimalIcon: PolyIconKind.flame,
                            iconColor: ink2,
                            title: tr('Яркий градиент'),
                            subtitle: tr(
                              'Насыщенное свечение фона и более прозрачное стекло панелей',
                            ),
                            trailing: PolySettingsSwitch(
                              value: grad.vivid && grad.mode != 'off',
                              onChanged: (next) async {
                                try {
                                  if (next && grad.mode == 'off') {
                                    await saveAppGradient(
                                      grad.copyWith(
                                        mode: 'color',
                                        color: grad.color ?? cs.primary,
                                        vivid: true,
                                      ),
                                    );
                                  } else {
                                    await saveAppGradient(
                                      grad.copyWith(vivid: next),
                                    );
                                  }
                                  tick();
                                } catch (_) {}
                              },
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ],
              ),
            ],
          ],
        );
      },
    );
  }

  Widget _buildThemeLibrarySubPage(ColorScheme cs) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? Colors.white : const Color(0xFF101012);
    return ValueListenableBuilder<String>(
      valueListenable: themePreset,
      builder: (context, _, _) {
        final isLegacy = !isFlowSurfacePreset();
        return Column(
          key: const ValueKey('interface_sub_library'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildSubPageHeader(
              cs,
              backLabel: tr('Настройки'),
              title: tr('Библиотека тем'),
              subtitle: isLegacy
                  ? tr('Выбран классический стиль — цвет и фон можно настроить отдельно')
                  : tr('Выберите стиль интерфейса'),
              onBack: () => _setInterfaceSubView(_InterfaceSubView.root),
              trailing: isLegacy
                  ? Material(
                      color: ink.withValues(alpha: isDark ? 0.055 : 0.045),
                      shape: StadiumBorder(
                        side: BorderSide(
                          color: ink.withValues(alpha: 0.14),
                          width: 1,
                        ),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        onTap: () =>
                            _setInterfaceSubView(_InterfaceSubView.appearance),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 13,
                            vertical: 6,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              PolyMinimalIcon(
                                PolyIconKind.palette,
                                size: 14,
                                color: ink.withValues(alpha: 0.86),
                              ),
                              const SizedBox(width: 6),
                              Text(
                                '${tr('Цвета и фон')} →',
                                style: TextStyle(
                                  fontSize: 12.2,
                                  fontWeight: FontWeight.w600,
                                  color: ink.withValues(alpha: 0.90),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    )
                  : null,
            ),
            const SizedBox(height: 18),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: DesktopTokens.panelDecoration(context),
              child: ThemePresetPicker(
                desktop: true,
                persist: !_inWidgetTest,
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildTwoColSplit(Widget left, Widget right) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
        final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.11);
        if (constraints.maxWidth < 740) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              left,
              const SizedBox(height: 24),
              right,
            ],
          );
        }
        final halfGap = constraints.maxWidth >= 1360 ? 38.0 : 28.0;
        return CustomPaint(
          painter: _SettingsCenterRulePainter(color: hairline),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Padding(
                  padding: EdgeInsets.only(right: halfGap),
                  child: left,
                ),
              ),
              Expanded(
                child: Padding(
                  padding: EdgeInsets.only(left: halfGap),
                  child: right,
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildInterfaceTab(ColorScheme cs) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.58);
    final ink3 = ink.withValues(alpha: isDark ? 0.34 : 0.40);

    final leftCol = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              tr('ТЕМА И ВИЗУАЛ'),
              style: TextStyle(
                fontSize: 10.2,
                fontWeight: FontWeight.w600,
                letterSpacing: 1.35,
                color: ink3,
              ),
            ),
            const Spacer(),
            MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => _setInterfaceSubView(_InterfaceSubView.themeLibrary),
                child: Text(
                  '${tr('ВСЕ ТЕМЫ')} ›',
                  style: TextStyle(
                    fontSize: 10.2,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 1.2,
                    color: ink2,
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        PolyQuickThemeRow(
          onSelectDark: () => _applyQuickPreset(flowDarkPresetId),
          onSelectLight: () => _applyQuickPreset(flowLightPresetId),
        ),
        const SizedBox(height: 10),
        _SettingsSection(
          title: '',
          children: [
            ValueListenableBuilder<ProgressBarCompanion>(
              valueListenable: progressBarCompanion,
              builder: (context, companion, _) {
                final sub = switch (companion) {
                  ProgressBarCompanion.none => tr(
                      'Спектральная полоса с капсулой и свечением',
                    ),
                  ProgressBarCompanion.waveform => tr(
                      'Акустические вертикальные столбики',
                    ),
                  ProgressBarCompanion.car => tr(
                      'Машинка с красным следом и фарами',
                    ),
                  ProgressBarCompanion.duck => tr(
                      'Уточка пульсирует в такт басу',
                    ),
                  ProgressBarCompanion.nyan => tr(
                      'Nyan-кот с 6-полосной радугой',
                    ),
                  ProgressBarCompanion.cosmic => tr(
                      'Космический градиент и звёздная пыль',
                    ),
                };
                return _SettingsRow(
                  icon: Icons.linear_scale_rounded,
                  minimalIcon: PolyIconKind.pbLine,
                  iconColor: ink2,
                  title: tr('Стиль прогресс-бара'),
                  subtitle: sub,
                  trailing: PolySettingsDropdown<ProgressBarCompanion>(
                    value: companion,
                    options: [
                      PolyDropdownOption(
                        value: ProgressBarCompanion.none,
                        label: tr('Полоса'),
                        iconKind: PolyIconKind.pbLine,
                      ),
                      PolyDropdownOption(
                        value: ProgressBarCompanion.waveform,
                        label: tr('Волна'),
                        iconKind: PolyIconKind.pbWave,
                      ),
                      PolyDropdownOption(
                        value: ProgressBarCompanion.car,
                        label: tr('Машинка'),
                        iconKind: PolyIconKind.pbCar,
                      ),
                      PolyDropdownOption(
                        value: ProgressBarCompanion.duck,
                        label: tr('Уточка'),
                        iconKind: PolyIconKind.pbDuck,
                      ),
                      PolyDropdownOption(
                        value: ProgressBarCompanion.nyan,
                        label: 'Nyan',
                        iconKind: PolyIconKind.pbNyan,
                      ),
                      PolyDropdownOption(
                        value: ProgressBarCompanion.cosmic,
                        label: tr('Космос'),
                        iconKind: PolyIconKind.pbCosmic,
                      ),
                    ],
                    onChanged: (v) {
                      tick();
                      unawaited(setProgressBarCompanion(v));
                    },
                  ),
                  below: PolyProgressBarPreviewStrip(style: companion),
                );
              },
            ),
            ValueListenableBuilder<double>(
              valueListenable: desktopUiZoom,
              builder: (_, zoom, _) => _SettingsRow(
                icon: Icons.zoom_in_rounded,
                minimalIcon: PolyIconKind.zoom,
                iconColor: ink2,
                title: tr('Масштаб интерфейса'),
                subtitle: tr('Размер шрифта и элементов'),
                trailing: PolySettingsDropdown<double>(
                  value: _snapZoom(zoom),
                  minMenuWidth: 140,
                  options: const [
                    PolyDropdownOption(value: 0.9, label: '90%'),
                    PolyDropdownOption(value: 1.0, label: '100%'),
                    PolyDropdownOption(value: 1.1, label: '110%'),
                    PolyDropdownOption(value: 1.25, label: '125%'),
                  ],
                  onChanged: (z) async {
                    await setDesktopUiZoom(z);
                    tick();
                  },
                ),
              ),
            ),
            AnimatedBuilder(
              animation: widget.nav,
              builder: (_, _) {
                final enabled = widget.nav.rightSideEnabled;
                return _SettingsRow(
                  icon: Icons.view_sidebar_rounded,
                  minimalIcon: PolyIconKind.sidebarToggle,
                  iconColor: ink2,
                  title: tr('Боковая панель очереди'),
                  subtitle: tr('Очередь, текст и похожие справа'),
                  trailing: PolySettingsSwitch(
                    value: enabled,
                    onChanged: widget.nav.setRightSideEnabled,
                  ),
                );
              },
            ),
            ValueListenableBuilder<bool>(
              valueListenable: snowEnabled,
              builder: (_, on, _) => _SettingsRow(
                key: const Key('ny_snow_settings_card'),
                icon: Icons.ac_unit_rounded,
                minimalIcon: PolyIconKind.snow,
                iconColor: ink2,
                title: tr('Новогодний снег'),
                subtitle: tr('Мягкий снегопад поверх интерфейса'),
                trailing: PolySettingsSwitch(
                  key: const Key('ny_snow_switch'),
                  value: on,
                  onChanged: (v) {
                    tick();
                    unawaited(setSnowEnabled(v));
                  },
                ),
              ),
            ),
          ],
        ),
      ],
    );

    final rightCol = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SettingsSection(
          title: tr('Поведение и система'),
          children: [
            ValueListenableBuilder<AnimationQuality>(
              valueListenable: animQuality,
              builder: (context, q, _) => _SettingsRow(
                icon: Icons.motion_photos_on_rounded,
                minimalIcon: PolyIconKind.clock,
                iconColor: ink2,
                title: tr('Анимации интерфейса'),
                subtitle: tr('Плавность переходов и фоновой волны'),
                trailing: PolySettingsDropdown<AnimationQuality>(
                  value: q,
                  minMenuWidth: 165,
                  options: [
                    PolyDropdownOption(
                      value: AnimationQuality.smooth,
                      label: tr('Все'),
                    ),
                    PolyDropdownOption(
                      value: AnimationQuality.reduced,
                      label: tr('Минимум'),
                    ),
                    PolyDropdownOption(
                      value: AnimationQuality.off,
                      label: tr('Выкл'),
                    ),
                  ],
                  onChanged: (v) {
                    tick();
                    unawaited(setAnimQuality(v));
                  },
                ),
              ),
            ),
            ValueListenableBuilder<AnimPausePolicy>(
              valueListenable: animPausePolicy,
              builder: (context, policy, _) => _SettingsRow(
                icon: Icons.energy_savings_leaf_rounded,
                minimalIcon: PolyIconKind.windowPause,
                iconColor: ink2,
                title: tr('Пауза анимаций'),
                subtitle: tr('Экономия GPU при неактивном окне'),
                trailing: PolySettingsDropdown<AnimPausePolicy>(
                  value: policy,
                  minMenuWidth: 175,
                  options: [
                    PolyDropdownOption(
                      value: AnimPausePolicy.unfocused,
                      label: tr('В фоне'),
                    ),
                    PolyDropdownOption(
                      value: AnimPausePolicy.minimized,
                      label: tr('Свёрнуто'),
                    ),
                    PolyDropdownOption(
                      value: AnimPausePolicy.never,
                      label: tr('Всегда'),
                    ),
                  ],
                  onChanged: (v) {
                    tick();
                    unawaited(setAnimPausePolicy(v));
                  },
                ),
              ),
            ),
            _SettingsRow(
              icon: Icons.translate_rounded,
              minimalIcon: PolyIconKind.globe,
              iconColor: ink2,
              title: tr('Язык / Language'),
              subtitle: tr('Язык интерфейса приложения'),
              trailing: PolySettingsDropdown<String>(
                key: const ValueKey('desktop_settings_lang_dropdown'),
                value: normalizeLang(appLang.value),
                minMenuWidth: 230,
                options: [
                  for (final opt in kSupportedLanguages)
                    PolyDropdownOption<String>(
                      value: opt.code,
                      label: opt.nativeLabel,
                      subtitle: opt.shortBadge,
                    ),
                ],
                onChanged: (code) async {
                  await setLang(code);
                  if (mounted) setState(() {});
                },
              ),
            ),
            _SettingsRow(
              icon: Icons.keyboard_rounded,
              minimalIcon: PolyIconKind.keyboard,
              iconColor: ink2,
              title: tr('Горячие клавиши'),
              subtitle: tr('Глобальные и локальные комбинации'),
              onTap: _openKeybindsDialog,
              trailing: PolySettingsButton(
                label: tr('Открыть'),
                onPressed: _openKeybindsDialog,
              ),
            ),
            ValueListenableBuilder<String>(
              valueListenable: themePreset,
              builder: (_, _, _) {
                if (isFlowSurfacePreset()) return const SizedBox.shrink();
                return _SettingsRow(
                  key: const Key('desktop_appearance_entry_card'),
                  icon: Icons.palette_outlined,
                  minimalIcon: PolyIconKind.palette,
                  iconColor: ink2,
                  title: tr('Цвета и фон'),
                  subtitle: tr('Акцент, градиент обложки или свой цвет'),
                  onTap: () =>
                      _setInterfaceSubView(_InterfaceSubView.appearance),
                  trailing: PolySettingsButton(
                    label: tr('Настроить'),
                    onPressed: () =>
                        _setInterfaceSubView(_InterfaceSubView.appearance),
                  ),
                );
              },
            ),
          ],
        ),
      ],
    );

    final Widget content = switch (_interfaceSubView) {
      _InterfaceSubView.appearance => _buildAppearanceSubPage(cs),
      _InterfaceSubView.themeLibrary => _buildThemeLibrarySubPage(cs),
      _InterfaceSubView.root => Column(
          key: const ValueKey('interface_sub_root'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildTwoColSplit(leftCol, rightCol),
            const SizedBox(height: 24),
            _SettingsSection(
              title: tr('Профиль'),
              children: const [
                ProfileThemeSourcePanel(desktop: true),
              ],
            ),
          ],
        ),
    };
    return AnimatedSwitcher(
      duration: isAnimationsOff
          ? Duration.zero
          : const Duration(milliseconds: 200),
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      transitionBuilder: (child, anim) => FadeTransition(
        opacity: anim,
        child: child,
      ),
      child: content,
    );
  }

  double _snapZoom(double z) {
    const allowed = [0.9, 1.0, 1.1, 1.25];
    var best = 1.0;
    var bestDiff = 999.0;
    for (final a in allowed) {
      final d = (a - z).abs();
      if (d < bestDiff) {
        best = a;
        bestDiff = d;
      }
    }
    return best;
  }

  Widget _buildWaveTab(ColorScheme cs) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final canvasBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.58);

    return ListenableBuilder(
      listenable: Listenable.merge([
        waveMood,
        waveCharacter,
        waveDurationFilter,
        waveShowStreak,
        waveWarm,
        waveListenedCount,
        waveStreak,
        waveBans,
        waveTrackBans,
        trackRadioDiscoveryMode,
        trackRadioFilterVariants,
        trackRadioLiveAdapt,
        trackRadioSeamless,
      ]),
      builder: (_, _) {
        final warm = waveWarm.value || waveListenedCount.value >= 30;
        final leftCol = _SettingsSection(
          title: tr('Персональный поток'),
          children: [
            _SettingsRow(
              icon: Icons.waves_rounded,
              minimalIcon: PolyIconKind.wave,
              iconColor: ink2,
              title: tr('Моя волна'),
              subtitle: warm
                  ? tr('Подбор настроен под ваш вкус и историю прослушиваний')
                  : '${waveListenedCount.value} / 30 ${tr('прослушиваний до разблокировки характеров')}',
              trailing: Wrap(
                spacing: 8,
                runSpacing: 6,
                alignment: WrapAlignment.end,
                children: [
                  PolySettingsButton(
                    label: tr('Включить'),
                    primary: true,
                    onPressed: () async {
                      final a = _safeAudio();
                      if (a == null) {
                        _snack(tr('Плеер не инициализирован'));
                        return;
                      }
                      try {
                        final list = await smartWave();
                        if (list.isNotEmpty) {
                          await a.playList(
                            list,
                            0,
                            more: smartWave,
                            wave: true,
                          );
                        }
                      } catch (e) {
                        _snack('${tr('Ошибка')}: $e');
                      }
                    },
                  ),
                  PolySettingsButton(
                    label: tr('Сбросить'),
                    onPressed: () async {
                      try {
                        await setWaveMood(0);
                        await setWaveCharacter(0);
                        await setWaveDurationFilter(true);
                        _rebuildWaveIfPlaying();
                        tick();
                      } catch (e) {
                        _snack('${tr('Ошибка')}: $e');
                      }
                    },
                  ),
                ],
              ),
            ),
            _SettingsRow(
              icon: Icons.mood_rounded,
              minimalIcon: PolyIconKind.wave,
              iconColor: ink2,
              title: tr('Настроение волны'),
              subtitle: tr('Эмоциональный вектор потока'),
              trailing: PolySettingsDropdown<int>(
                value: waveMood.value,
                minMenuWidth: 180,
                options: [
                  PolyDropdownOption(value: 0, label: tr('Любое')),
                  PolyDropdownOption(value: 2, label: tr('Бодрое')),
                  PolyDropdownOption(value: 3, label: tr('Спокойное')),
                  PolyDropdownOption(value: 1, label: tr('Грустное')),
                  PolyDropdownOption(value: 4, label: tr('Мрачное')),
                ],
                onChanged: (id) async {
                  tick();
                  try {
                    await setWaveMood(id);
                    _rebuildWaveIfPlaying();
                  } catch (e) {
                    _snack('${tr('Ошибка')}: $e');
                  }
                },
              ),
            ),
            _SettingsRow(
              icon: Icons.explore_rounded,
              minimalIcon: PolyIconKind.tune,
              iconColor: ink2,
              title: tr('Характер потока'),
              subtitle: warm
                  ? tr('Как часто предлагать незнакомые треки')
                  : tr('Откроется после 30 прослушиваний в волне'),
              trailing: PolySettingsDropdown<int>(
                value: waveCharacter.value,
                minMenuWidth: 185,
                options: [
                  PolyDropdownOption(value: 0, label: tr('Всё')),
                  PolyDropdownOption(
                    value: 1,
                    label: tr('Любимое'),
                    locked: !warm,
                  ),
                  PolyDropdownOption(
                    value: 4,
                    label: tr('Знакомое'),
                    locked: !warm,
                  ),
                  PolyDropdownOption(
                    value: 2,
                    label: tr('Незнакомое'),
                    locked: !warm,
                  ),
                  PolyDropdownOption(
                    value: 3,
                    label: tr('Популярное'),
                    locked: !warm,
                  ),
                ],
                onChanged: (id) async {
                  if (!warm && id != 0) {
                    _snack(
                      tr(
                        'Послушайте ещё немного треков, чтобы открыть все режимы',
                      ),
                    );
                    return;
                  }
                  tick();
                  try {
                    await setWaveCharacter(id);
                    _rebuildWaveIfPlaying();
                  } catch (e) {
                    _snack('${tr('Ошибка')}: $e');
                  }
                },
              ),
            ),
          ],
        );

        final rightCol = _SettingsSection(
          title: tr('Фильтры и серия'),
          children: [
            _SettingsRow(
              icon: Icons.schedule_rounded,
              minimalIcon: PolyIconKind.clock,
              iconColor: ink2,
              title: tr('Фильтр длительности'),
              subtitle: tr(
                'Отсеивать слишком короткие и очень длинные треки',
              ),
              trailing: PolySettingsSwitch(
                value: waveDurationFilter.value,
                onChanged: (v) async {
                  try {
                    await setWaveDurationFilter(v);
                    _rebuildWaveIfPlaying();
                  } catch (e) {
                    _snack('${tr('Ошибка')}: $e');
                  }
                },
              ),
            ),
            _SettingsRow(
              icon: Icons.local_fire_department_rounded,
              minimalIcon: PolyIconKind.flame,
              iconColor: ink2,
              title: tr('Огонёк треков подряд'),
              subtitle: waveStreak.value.streak > 0
                  ? '${tr('Текущая серия')}: ${waveStreak.value.streak}'
                  : tr('Показывать серию прослушиваний без пропусков'),
              trailing: PolySettingsSwitch(
                value: waveShowStreak.value,
                onChanged: (v) async {
                  try {
                    await setWaveShowStreak(v);
                  } catch (e) {
                    _snack('${tr('Ошибка')}: $e');
                  }
                },
              ),
            ),
            _SettingsRow(
              icon: Icons.favorite_outline_rounded,
              minimalIcon: PolyIconKind.heart,
              iconColor: ink2,
              title: tr('Любимые артисты'),
              subtitle: tr('Выбери исполнителей — волна подстроится под них'),
              onTap: _openWaveTastePicker,
              trailing: Wrap(
                spacing: 10,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                alignment: WrapAlignment.end,
                children: [
                  if (_waveFollowedArtists.isNotEmpty)
                    WaveFollowedArtistsPreview(
                      artists: [
                        for (final a in _waveFollowedArtists)
                          (name: a.name, avatar: a.avatar),
                      ],
                      cutoutColor: canvasBg,
                      avatarSize: 24,
                    ),
                  PolySettingsButton(
                    label: tr('Выбрать'),
                    onPressed: _openWaveTastePicker,
                  ),
                ],
              ),
            ),
            _SettingsRow(
              icon: Icons.shuffle_rounded,
              minimalIcon: PolyIconKind.shuffle,
              iconColor: ink2,
              title: tr('Встряхнуть волну'),
              subtitle: tr('Сменить текущее направление и открыть свежих артистов'),
              onTap: _shakingWave ? null : _onShakeWave,
              trailing: PolySettingsButton(
                label: tr('Встряхнуть'),
                leading: _shakingWave
                    ? SizedBox.square(
                        dimension: 13,
                        child: PolyLiquidLoader(
                          strokeWidth: 1.8,
                          color: ink,
                        ),
                      )
                    : null,
                onPressed: _shakingWave ? null : _onShakeWave,
              ),
            ),
            _SettingsRow(
              icon: Icons.block_rounded,
              minimalIcon: PolyIconKind.ban,
              iconColor: ink2,
              title: tr('Скрытые треки и артисты'),
              subtitle: (waveTrackBans.value.length + waveBans.value.length) == 0
                  ? tr('Никто не скрыт')
                  : '${waveTrackBans.value.length + waveBans.value.length} ${tr('скрыто из волны')}',
              onTap: _openWaveBansDialog,
              trailing: PolySettingsButton(
                label: (waveTrackBans.value.length + waveBans.value.length) == 0
                    ? tr('Открыть')
                    : '${tr('Открыть')} (${waveTrackBans.value.length + waveBans.value.length})',
                onPressed: _openWaveBansDialog,
              ),
            ),
          ],
        );

        final trackRadioSection = _SettingsSection(
          title: tr('Радио по треку'),
          children: [
            _SettingsRow(
              icon: Icons.explore_rounded,
              minimalIcon: PolyIconKind.wave,
              iconColor: ink2,
              title: tr('Уровень открытий'),
              subtitle: tr(
                'Баланс между похожими хитами и малоизвестными артистами',
              ),
              trailing: PolySettingsDropdown<int>(
                value: trackRadioDiscoveryMode.value,
                minMenuWidth: 195,
                options: [
                  PolyDropdownOption(
                    value: 0,
                    label: tr('Знакомое и популярное'),
                  ),
                  PolyDropdownOption(
                    value: 1,
                    label: tr('Сбалансированно'),
                  ),
                  PolyDropdownOption(
                    value: 2,
                    label: tr('Редкие находки'),
                  ),
                ],
                onChanged: (mode) async {
                  tick();
                  await setTrackRadioDiscoveryMode(mode);
                },
              ),
            ),
            _SettingsRow(
              icon: Icons.tune_rounded,
              minimalIcon: PolyIconKind.ban,
              iconColor: ink2,
              title: tr('Фильтр ремиксов и вариаций'),
              subtitle: tr(
                'Скрывать ремиксы, slowed, sped up, live и каверы',
              ),
              trailing: PolySettingsSwitch(
                value: trackRadioFilterVariants.value,
                onChanged: (v) async {
                  tick();
                  await setTrackRadioFilterVariants(v);
                },
              ),
            ),
            _SettingsRow(
              icon: Icons.auto_awesome_rounded,
              minimalIcon: PolyIconKind.heart,
              iconColor: ink2,
              title: tr('Адаптация к пропускам и лайкам'),
              subtitle: tr(
                'Убирать пропущенных артистов и усиливать понравившиеся треки',
              ),
              trailing: PolySettingsSwitch(
                value: trackRadioLiveAdapt.value,
                onChanged: (v) async {
                  tick();
                  await setTrackRadioLiveAdapt(v);
                },
              ),
            ),
            _SettingsRow(
              icon: Icons.playlist_play_rounded,
              minimalIcon: PolyIconKind.queue,
              iconColor: ink2,
              title: tr('Не перезапускать текущий трек'),
              subtitle: tr(
                'Подменять только следующую очередь без обрыва воспроизведения',
              ),
              trailing: PolySettingsSwitch(
                value: trackRadioSeamless.value,
                onChanged: (v) async {
                  tick();
                  await setTrackRadioSeamless(v);
                },
              ),
            ),
          ],
        );

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildTwoColSplit(leftCol, rightCol),
            const SizedBox(height: 18),
            trackRadioSection,
          ],
        );
      },
    );
  }

  Widget _buildPlaybackTab(ColorScheme cs) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.58);
    final a = _safeAudio();

    String sleepSubtitle() {
      if (a == null) return tr('Выключен');
      final at = a.sleepAt;
      final trk = a.sleepAfterTracks;
      if (trk != null && trk > 0) {
        return '${tr('Через треков')}: $trk';
      }
      if (at != null && at.isAfter(DateTime.now())) {
        final mins = at.difference(DateTime.now()).inMinutes + 1;
        return '${tr('Через')} $mins ${tr('мин')}';
      }
      return tr('Выключен');
    }

    final leftCol = _SettingsSection(
      title: tr('Воспроизведение и вывод'),
      children: [
        if (_isDesktopNative)
          _SettingsRow(
            icon: Icons.speaker_rounded,
            minimalIcon: PolyIconKind.speaker,
            iconColor: ink2,
            title: _outputDeviceLabel,
            subtitle: _selectedWasapiDevice ?? tr('Системное по умолчанию'),
            trailing: PolySettingsButton(
              label: tr('Выбрать'),
              onPressed: _openWasapiDialog,
            ),
          ),
        _SettingsRow(
          icon: Icons.tune_rounded,
          minimalIcon: PolyIconKind.eq,
          iconColor: ink2,
          title: tr('Эквалайзер'),
          subtitle: tr('Общий и индивидуальный пресет для каждого трека'),
          trailing: PolySettingsButton(
            label: tr('Открыть'),
            primary: true,
            onPressed: () => showDesktopEqualizerDialog(context),
          ),
        ),
        _SettingsRow(
          icon: Icons.high_quality_rounded,
          minimalIcon: PolyIconKind.quality,
          iconColor: ink2,
          title: tr('Качество потока'),
          subtitle: tr('Автоматически подбирает оптимальный битрейт'),
          trailing: PolySettingsDropdown<String>(
            value: const ['0', '160', '64'].contains(_streamKbps)
                ? _streamKbps
                : '0',
            minMenuWidth: 205,
            options: [
              PolyDropdownOption(
                value: '0',
                label: tr('Высокое'),
                subtitle: tr('Макс. качество'),
              ),
              PolyDropdownOption(
                value: '160',
                label: tr('Обычное'),
                subtitle: '128–160 kbps',
              ),
              PolyDropdownOption(
                value: '64',
                label: tr('Экономия'),
                subtitle: tr('Мин. трафик'),
              ),
            ],
            onChanged: (v) async {
              final normalized = normalizeDesktopStreamKbps(v);
              setState(() => _streamKbps = normalized);
              try {
                await setSetting(key: 'stream_kbps', value: normalized);
                await setStreamQuality(maxKbps: int.tryParse(normalized) ?? 0);
                _safeAudio()?.onPrefetchPolicyChanged(invalidateCache: true);
              } catch (_) {}
              tick();
            },
          ),
        ),
        _SettingsRow(
          icon: Icons.blur_on_rounded,
          minimalIcon: PolyIconKind.crossfade,
          iconColor: ink2,
          title: tr('Плавные переходы'),
          subtitle: tr('Кроссфейд при переключении треков'),
          trailing: PolySettingsDropdown<int>(
            value: _fadeSec,
            minMenuWidth: 145,
            options: [
              PolyDropdownOption(value: 0, label: tr('Выкл')),
              PolyDropdownOption(value: 3, label: '3 ${tr('с')}'),
              PolyDropdownOption(value: 6, label: '6 ${tr('с')}'),
            ],
            onChanged: (v) async {
              setState(() => _fadeSec = v);
              _safeAudio()?.fadeSec = v;
              try {
                await setSetting(key: 'audio_fade', value: '$v');
              } catch (_) {}
              tick();
            },
          ),
        ),
        _SettingsRow(
          icon: Icons.graphic_eq_rounded,
          minimalIcon: PolyIconKind.normalize,
          iconColor: ink2,
          title: tr('Выравнивание громкости'),
          subtitle: tr('Одинаковый уровень громкости между треками'),
          trailing: PolySettingsSwitch(
            value: _normLoudness,
            onChanged: (v) async {
              setState(() => _normLoudness = v);
              try {
                await setSetting(
                  key: 'audio_norm_loudness',
                  value: v ? '1' : '0',
                );
                await _safeAudio()?.setLoudnessNorm(v);
              } catch (_) {}
            },
          ),
        ),
      ],
    );

    final rightCol = _SettingsSection(
      title: tr('Таймер и кэш'),
      children: [
        _SettingsRow(
          icon: Icons.bedtime_rounded,
          minimalIcon: PolyIconKind.moon,
          iconColor: ink2,
          title: tr('Таймер сна'),
          subtitle: sleepSubtitle(),
          trailing: PolySettingsButton(
            label: tr('Настроить'),
            onPressed: () async {
              await showDesktopSleepDialog(context);
              if (mounted) setState(() {});
            },
          ),
        ),
        ValueListenableBuilder<bool>(
          valueListenable: cacheOn,
          builder: (_, enabled, _) => _SettingsRow(
            icon: Icons.cached_rounded,
            minimalIcon: PolyIconKind.cache,
            iconColor: ink2,
            title: tr('Кэшировать треки'),
            subtitle: _loadingStorage
                ? tr('Подсчёт...')
                : _formatCacheStat(_cacheCount, _cacheMb),
            trailing: PolySettingsSwitch(
              value: enabled,
              onChanged: (v) async {
                cacheOn.value = v;
                try {
                  await setSetting(
                    key: 'cache_enabled',
                    value: v ? '1' : '0',
                  );
                  await setCacheEnabled(on_: v);
                  _safeAudio()?.onPrefetchPolicyChanged(invalidateCache: !v);
                } catch (_) {}
              },
            ),
          ),
        ),
        _SettingsRow(
          icon: Icons.data_usage_rounded,
          minimalIcon: PolyIconKind.database,
          iconColor: ink2,
          title: tr('Лимит кэша'),
          subtitle: tr('Максимум временных файлов'),
          trailing: PolySettingsDropdown<int>(
            value: _cacheLimitMb,
            minMenuWidth: 150,
            options: const [
              PolyDropdownOption(value: 256, label: '256 MB'),
              PolyDropdownOption(value: 512, label: '512 MB'),
              PolyDropdownOption(value: 1024, label: '1 GB'),
              PolyDropdownOption(value: 2048, label: '2 GB'),
            ],
            onChanged: (mb) async {
              setState(() => _cacheLimitMb = mb);
              try {
                await setSetting(key: 'cache_limit_mb', value: '$mb');
                await setCacheLimitMb(mb: BigInt.from(mb));
              } catch (_) {}
            },
          ),
        ),
      ],
    );

    return _buildTwoColSplit(leftCol, rightCol);
  }

  Widget _buildPrivacyTab(ColorScheme cs) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.58);

    final leftCol = _SettingsSection(
      title: tr('Приватность и профиль'),
      children: [
        ValueListenableBuilder<bool>(
          valueListenable: incognitoOn,
          builder: (_, inc, _) => _SettingsRow(
            icon: Icons.visibility_off_rounded,
            minimalIcon: PolyIconKind.eyeOff,
            iconColor: ink2,
            title: tr('Режим инкогнито'),
            subtitle: tr(
              'Не сохранять историю прослушиваний и не обновлять вкус',
            ),
            trailing: PolySettingsSwitch(
              value: inc,
              onChanged: (v) async {
                incognitoOn.value = v;
                try {
                  await setSetting(
                    key: 'incognito',
                    value: v ? '1' : '0',
                  );
                } catch (_) {}
                tick();
              },
            ),
          ),
        ),
        _SettingsRow(
          icon: Icons.lock_person_rounded,
          minimalIcon: PolyIconKind.shield,
          iconColor: ink2,
          title: tr('Видимость профиля'),
          subtitle: tr(
            'Кто видит профиль, статистику, плейлисты и приглашения',
          ),
          trailing: PolySettingsButton(
            label: tr('Настроить'),
            onPressed: _openPrivacyDialog,
          ),
        ),
      ],
    );

    final rightCol = _SettingsSection(
      title: tr('Сообщество'),
      children: [
        _SettingsRow(
          icon: Icons.group_rounded,
          minimalIcon: PolyIconKind.together,
          iconColor: ink2,
          title: tr('Друзья и заявки'),
          subtitle: tr('Поиск пользователей, друзья и заявки в друзья'),
          trailing: PolySettingsButton(
            label: tr('Открыть'),
            onPressed: _openFriendsDialog,
          ),
        ),
      ],
    );

    return _buildTwoColSplit(leftCol, rightCol);
  }

  Widget _buildStorageTab(ColorScheme cs) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.58);

    final storageSection = _SettingsSection(
      title: tr('Хранилище и загрузки'),
      children: [
            _SettingsRow(
              icon: Icons.cleaning_services_rounded,
              minimalIcon: PolyIconKind.database,
              iconColor: ink2,
              title: tr('Кэш аудио'),
              subtitle: _loadingStorage
                  ? tr('Подсчёт...')
                  : _formatCacheStat(_cacheCount, _cacheMb),
              trailing: PolySettingsButton(
                label: tr('Очистить'),
                onPressed: _clearCacheConfirmed,
              ),
            ),
            if (!kIsWeb)
              ValueListenableBuilder<NextTrackPrefetchMode>(
                valueListenable: nextTrackPrefetchMode,
                builder: (_, mode, _) => _SettingsRow(
                  icon: Icons.bolt_rounded,
                  minimalIcon: PolyIconKind.cache,
                  iconColor: ink2,
                  title: tr('Предзагрузка следующего трека'),
                  subtitle: tr(
                    'Кэширует следующий трек на диск для старта без задержек',
                  ),
                  trailing: PolySettingsDropdown<NextTrackPrefetchMode>(
                    key: const ValueKey('desktop_next_track_prefetch_dropdown'),
                    value: mode,
                    minMenuWidth: 165,
                    options: [
                      PolyDropdownOption(
                        value: NextTrackPrefetchMode.always,
                        label: tr('Всегда'),
                      ),
                      PolyDropdownOption(
                        value: NextTrackPrefetchMode.wifi,
                        label: tr('Только Wi-Fi'),
                      ),
                      PolyDropdownOption(
                        value: NextTrackPrefetchMode.off,
                        label: tr('Выкл'),
                      ),
                    ],
                    onChanged: (v) async {
                      tick();
                      await setNextTrackPrefetchMode(v);
                      _safeAudio()?.onPrefetchPolicyChanged();
                    },
                  ),
                ),
              ),
            _SettingsRow(
              icon: Icons.download_done_rounded,
              minimalIcon: PolyIconKind.download,
              iconColor: ink2,
              title: tr('Скачанные треки'),
              subtitle: _loadingStorage
                  ? tr('Подсчёт...')
                  : '${_formatCacheStat(_downloadsCount, _downloadsMb)} · Music/Poly Music',
              trailing: Wrap(
                spacing: 6,
                runSpacing: 6,
                alignment: WrapAlignment.end,
                children: [
                  PolySettingsButton(
                    label: tr('Открыть'),
                    onPressed: () {
                      final nav = DesktopNavScope.maybeOf(context);
                      if (nav != null) {
                        nav.openPlaylist(downloadsTileId);
                      } else {
                        Navigator.of(context).push(
                          MaterialPageRoute(
                            builder: (_) => const DownloadsPage(),
                          ),
                        );
                      }
                    },
                  ),
                  PolySettingsButton(
                    label: tr('Папка'),
                    onPressed: () async {
                      try {
                        final tracks =
                            await OfflineManager.instance.getDownloadedTracks();
                        final opened = await openMusicFolder(tracks);
                        if (opened != null && mounted) {
                          _snack(
                            tr('Открыта папка: {p}').replaceAll('{p}', opened),
                          );
                        }
                      } catch (e) {
                        _snack('${tr('Ошибка')}: $e');
                      }
                    },
                  ),
                  PolySettingsButton(
                    label: tr('Удалить'),
                    danger: true,
                    onPressed: _clearDownloadsConfirmed,
                  ),
                ],
              ),
            ),
            if (!kIsWeb)
              _DesktopAutoDownloadSettingsRows(ink2: ink2),
            if (canOpenYearReview())
              _SettingsRow(
                icon: Icons.auto_awesome_rounded,
                minimalIcon: PolyIconKind.pbCosmic,
                iconColor: ink2,
                title: tr('Итоги года 2026'),
                subtitle: isYearReviewWindowOpen()
                    ? tr('Твои любимые треки, артисты и карточка 2026 года')
                    : tr('Предпросмотр итогов года (откроется всем 31 декабря)'),
                trailing: PolySettingsButton(
                  label: tr('Открыть'),
                  onPressed: () => openYearReview(context),
                ),
              ),
            ValueListenableBuilder<int>(
              valueListenable: historyVersion,
              builder: (_, _, _) => _SettingsRow(
                icon: Icons.history_rounded,
                minimalIcon: PolyIconKind.history,
                iconColor: ink2,
                title: tr('История прослушиваний'),
                subtitle:
                    '$_listenCount ${plural(_listenCount, 'трек', 'трека', 'треков', 'track', 'tracks')}',
                trailing: PolySettingsButton(
                  label: tr('Очистить'),
                  onPressed: _clearListenHistoryConfirmed,
                ),
              ),
            ),
            _SettingsRow(
              icon: Icons.manage_search_rounded,
              minimalIcon: PolyIconKind.search,
              iconColor: ink2,
              title: tr('История поиска'),
              subtitle:
                  '$_searchCount ${plural(_searchCount, 'запрос', 'запроса', 'запросов', 'query', 'queries')}',
              trailing: PolySettingsButton(
                label: tr('Очистить'),
                onPressed: _clearSearchHistoryConfirmed,
              ),
            ),
            _SettingsRow(
              icon: Icons.library_add_rounded,
              minimalIcon: PolyIconKind.importIcon,
              iconColor: ink2,
              title: tr('Импорт медиатеки'),
              subtitle: tr('Перенести лайки и плейлисты из других сервисов'),
              trailing: PolySettingsButton(
                label: tr('Импорт'),
                primary: true,
                onPressed: () => openImport(context),
              ),
            ),
      ],
    );

    final feedbackBlock = KeyedSubtree(
      key: _feedbackSectionKey,
      child: _DesktopFeedbackSection(
        highlight: _highlightFeedbackCard,
      ),
    );

    final rightCol = ListenableBuilder(
      listenable: Listenable.merge([AppUpdater.instance, autoUpdateOn]),
      builder: (context, _) {
        final updater = AppUpdater.instance;
        final rel = updater.available;
        final defaultSub = _isLinux
            ? tr('Настольный клиент для Linux')
            : tr('Настольный клиент для Windows');
        final sub = updater.status ?? defaultSub;
        final showBusySpinner = updater.stage == UpdateStage.checking ||
            updater.stage == UpdateStage.verifying ||
            updater.stage == UpdateStage.installing;

        Widget trailing;
        if (updater.stage == UpdateStage.downloading) {
          trailing = PolySettingsButton(
            label: tr('Отмена'),
            onPressed: updater.cancel,
          );
        } else if (showBusySpinner) {
          trailing = const SizedBox(
            width: 20,
            height: 20,
            child: PolyLiquidLoader(strokeWidth: 2),
          );
        } else if (updater.isReadyToRestart) {
          trailing = PolySettingsButton(
            label: tr('Перезапустить'),
            primary: true,
            onPressed: () => unawaited(updater.relaunchUpdatedApp()),
          );
        } else if (rel != null) {
          trailing = PolySettingsButton(
            label: updater.isReadyToInstall
                ? tr('Установить')
                : tr('Обновить'),
            primary: true,
            onPressed: () => unawaited(
              updater.downloadAndApply(rel, background: false),
            ),
          );
        } else {
          trailing = PolySettingsButton(
            label: tr('Проверить'),
            onPressed: _checkUpdates,
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            KeyedSubtree(
              key: _updateSectionKey,
              child: _SettingsSection(
                title: tr('Система и обновления'),
                highlight: _highlightUpdateCard,
                children: [
                  _SettingsRow(
                    icon: Icons.music_note_rounded,
                    minimalIcon: PolyIconKind.download,
                    iconColor: ink2,
                    title: _versionLabel,
                    subtitle: sub,
                    trailing: trailing,
                  ),
                  if (updater.progress != null ||
                      (rel != null && rel.notes.isNotEmpty))
                    Padding(
                      padding: const EdgeInsets.fromLTRB(33, 0, 0, 14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (rel != null && rel.notes.isNotEmpty) ...[
                            ExpandableReleaseNotes(
                              notes: rel.notes,
                              collapsedMaxLines: 4,
                              style: TextStyle(
                                fontSize: 12.3,
                                height: 1.44,
                                color: ink2,
                              ),
                              toggleColor: ink,
                              onOpenHistory: () => showChangelogSheet(
                                context,
                                currentVersion: _versionLabel,
                              ),
                            ),
                            if (updater.progress != null)
                              const SizedBox(height: 8),
                          ],
                          if (updater.progress != null)
                            ClipRRect(
                              borderRadius: BorderRadius.circular(8),
                              child: LinearProgressIndicator(
                                value: updater.progress == 0
                                    ? null
                                    : updater.progress,
                                minHeight: 5,
                              ),
                            ),
                        ],
                      ),
                    ),
                  _SettingsRow(
                    icon: Icons.article_outlined,
                    minimalIcon: PolyIconKind.history,
                    iconColor: ink2,
                    title: tr('История обновлений'),
                    subtitle: tr(
                      'Список исправлений и новых функций по версиям',
                    ),
                    trailing: PolySettingsButton(
                      label: tr('Открыть'),
                      onPressed: () {
                        tick();
                        unawaited(
                          showChangelogSheet(
                            context,
                            currentVersion: _versionLabel,
                          ),
                        );
                      },
                    ),
                  ),
                  _SettingsRow(
                    icon: Icons.autorenew_rounded,
                    minimalIcon: PolyIconKind.cache,
                    iconColor: ink2,
                    title: tr('Автообновление в фоне'),
                    subtitle: tr(
                      'Скачивает и подготавливает обновления автоматически',
                    ),
                    trailing: PolySettingsSwitch(
                      value: autoUpdateOn.value,
                      onChanged: (v) => unawaited(setAutoUpdateEnabled(v)),
                    ),
                  ),
                  if (_isDesktopNative)
                    _DesktopDiscordRpcSettingsRows(ink2: ink2),
                  if (_isDesktopNative)
                    _DesktopMiniPlayerSettingsRows(ink: ink, ink2: ink2),
                ],
              ),
            ),
          ],
        );
      },
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth < 740) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              storageSection,
              const SizedBox(height: 24),
              rightCol,
              const SizedBox(height: 26),
              feedbackBlock,
            ],
          );
        }
        return _buildTwoColSplit(
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              storageSection,
              const SizedBox(height: 26),
              feedbackBlock,
            ],
          ),
          rightCol,
        );
      },
    );
  }
}

String _formatCacheStat(int count, double mb) {
  final size = mb >= 1024
      ? '${(mb / 1024).toStringAsFixed(2)} GB'
      : '${mb.toStringAsFixed(1)} MB';
  return '$count ${plural(count, 'трек', 'трека', 'треков', 'track', 'tracks')} · $size';
}

// ---------------------------------------------------------------------------
// Shared /desktop Settings Panel Building Blocks
// ---------------------------------------------------------------------------

class _SettingsCenterRulePainter extends CustomPainter {
  const _SettingsCenterRulePainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final x = size.width / 2.0;
    canvas.drawLine(
      Offset(x, 0),
      Offset(x, size.height),
      Paint()
        ..color = color
        ..strokeWidth = 1,
    );
  }

  @override
  bool shouldRepaint(covariant _SettingsCenterRulePainter oldDelegate) =>
      oldDelegate.color != color;
}

class _SettingsSection extends StatelessWidget {
  const _SettingsSection({
    required this.title,
    required this.children,
    this.highlight = false,
  });

  final String title;
  final List<Widget> children;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink3 = ink.withValues(alpha: isDark ? 0.34 : 0.40);
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.11);

    return AnimatedContainer(
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
      padding: highlight ? const EdgeInsets.all(12) : EdgeInsets.zero,
      decoration: highlight
          ? BoxDecoration(
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: ink.withValues(alpha: 0.36),
                width: 1,
              ),
            )
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Text(
                title.toUpperCase(),
                style: TextStyle(
                  fontSize: 10.2,
                  fontWeight: FontWeight.w600,
                  letterSpacing: 1.35,
                  color: ink3,
                ),
              ),
            ),
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0)
              Divider(
                height: 1,
                thickness: 1,
                color: hairline,
              ),
            children[i],
          ],
        ],
      ),
    );
  }
}

class _SettingsRow extends StatelessWidget {
  const _SettingsRow({
    super.key,
    required this.icon,
    required this.iconColor,
    required this.title,
    this.minimalIcon,
    this.subtitle,
    this.trailing,
    this.onTap,
    this.below,
  });

  final IconData icon;
  final PolyIconKind? minimalIcon;
  final Color iconColor;
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;
  final Widget? below;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink2 = ink.withValues(alpha: isDark ? 0.54 : 0.58);

    final leadingIcon = SizedBox(
      width: 20,
      height: 20,
      child: Center(
        child: minimalIcon != null
            ? PolyMinimalIcon(
                minimalIcon!,
                size: 17,
                color: ink2,
              )
            : Icon(icon, size: 17, color: ink2),
      ),
    );
    final textBlock = FlowTextVeil(
      padX: 24,
      padY: 12,
      strength: 0.88,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: ink,
            ),
          ),
          if (subtitle != null && subtitle!.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              subtitle!,
              style: TextStyle(
                fontSize: 11.6,
                color: ink2,
              ),
            ),
          ],
        ],
      ),
    );

    final content = Padding(
      padding: const EdgeInsets.symmetric(vertical: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (trailing == null)
            Row(
              children: [
                leadingIcon,
                const SizedBox(width: 13),
                Expanded(child: textBlock),
              ],
            )
          else
            LayoutBuilder(
              builder: (context, constraints) {
                if (constraints.hasBoundedWidth && constraints.maxWidth < 260) {
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          leadingIcon,
                          const SizedBox(width: 13),
                          Expanded(child: textBlock),
                        ],
                      ),
                      Padding(
                        padding: const EdgeInsets.only(left: 33, top: 10),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: trailing!,
                        ),
                      ),
                    ],
                  );
                }
                final maxTrailingW = constraints.hasBoundedWidth
                    ? math.max(0.0, constraints.maxWidth - 150.0)
                    : double.infinity;
                return Row(
                  children: [
                    leadingIcon,
                    const SizedBox(width: 13),
                    Expanded(child: textBlock),
                    const SizedBox(width: 12),
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: maxTrailingW),
                      child: trailing!,
                    ),
                  ],
                );
              },
            ),
          ?below,
        ],
      ),
    );

    if (onTap == null) return content;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: content,
      ),
    );
  }
}

class _SegmentedPills<T> extends StatelessWidget {
  const _SegmentedPills({
    required this.value,
    required this.options,
    required this.onChanged,
  });

  final T value;
  final List<({T value, String label, IconData? icon})> options;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: cs.onSurface.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: cs.onSurface.withValues(alpha: 0.09)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final opt in options)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 1),
              child: InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () => onChanged(opt.value),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  curve: Curves.easeOutCubic,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 11,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: value == opt.value
                        ? cs.primary.withValues(alpha: 0.20)
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (opt.icon != null) ...[
                        Icon(
                          opt.icon,
                          size: 14,
                          color: value == opt.value
                              ? cs.primary
                              : cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: 5),
                      ],
                      Text(
                        opt.label,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: value == opt.value
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: value == opt.value
                              ? cs.onSurface
                              : cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _ShowcaseArtStrip extends StatelessWidget {
  const _ShowcaseArtStrip({
    required this.tracks,
    required this.selectedArt,
    required this.onSelect,
  });

  final List<Track> tracks;
  final String? selectedArt;
  final ValueChanged<String> onSelect;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    if (tracks.isEmpty) {
      return Text(
        tr('Добавьте треки в избранное или послушайте музыку, чтобы выбрать обложку'),
        style: TextStyle(
          fontSize: 12,
          color: cs.onSurfaceVariant,
        ),
      );
    }
    return SizedBox(
      height: 58,
      child: ListView.separated(
        padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
        scrollDirection: Axis.horizontal,
        itemCount: tracks.length,
        separatorBuilder: (_, _) => const SizedBox(width: 8),
        itemBuilder: (_, i) {
          final t = tracks[i];
          final art = t.artwork ?? '';
          final isSel = art.isNotEmpty && art == selectedArt;
          return Tooltip(
            message: t.title,
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: () => onSelect(art),
              child: Container(
                width: 54,
                height: 54,
                decoration: BoxDecoration(
                  color: isDark
                      ? const Color(0xFF14151A)
                      : const Color(0xFFE6E4DD),
                  borderRadius: BorderRadius.circular(10),
                ),
                foregroundDecoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: isSel ? cs.primary : ink.withValues(alpha: 0.12),
                    width: isSel ? 2.2 : 1,
                  ),
                ),
                clipBehavior: Clip.antiAlias,
                child: Padding(
                  padding: EdgeInsets.all(isSel ? 1.5 : 0.5),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(isSel ? 8.5 : 9.5),
                    child: SizedBox.expand(
                      child: artImage(art, size: 54),
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Desktop Dialogs inside Settings
// ---------------------------------------------------------------------------

Widget _buildSettingsDialog(
  BuildContext context, {
  required double maxWidth,
  double? maxHeight,
  required Widget child,
}) {
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
  final border = isDark
      ? Colors.white.withValues(alpha: 0.13)
      : const Color(0xFF101012).withValues(alpha: 0.12);
  return Theme(
    data: desktopSolidDialogTheme(context),
    child: Dialog(
      backgroundColor: bg,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: border, width: 1),
      ),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: maxWidth,
          maxHeight: maxHeight ?? double.infinity,
        ),
        child: Padding(
          padding: const EdgeInsets.all(22),
          child: child,
        ),
      ),
    ),
  );
}

class _DesktopColorPickerDialog extends StatefulWidget {
  const _DesktopColorPickerDialog({
    required this.title,
    required this.initialColor,
  });

  final String title;
  final Color initialColor;

  @override
  State<_DesktopColorPickerDialog> createState() =>
      _DesktopColorPickerDialogState();
}

class _DesktopColorPickerDialogState extends State<_DesktopColorPickerDialog> {
  static const double _wheelSize = 208.0;
  static const List<Color> _wheelHueColors = <Color>[
    Color(0xFFFF0000),
    Color(0xFFFFFF00),
    Color(0xFF00FF00),
    Color(0xFF00FFFF),
    Color(0xFF0000FF),
    Color(0xFFFF00FF),
    Color(0xFFFF0000),
  ];

  late Color _color = widget.initialColor;
  late final TextEditingController _hex = TextEditingController(
    text: colorToHex(widget.initialColor).replaceFirst('#', '').toUpperCase(),
  );
  double _hue = 0;
  double _sat = 0.8;
  double _val = 0.9;

  @override
  void initState() {
    super.initState();
    final hsv = HSVColor.fromColor(widget.initialColor);
    _hue = hsv.hue;
    _sat = hsv.saturation;
    _val = hsv.value;
  }

  @override
  void dispose() {
    _hex.dispose();
    super.dispose();
  }

  void _fromHsv() {
    final c = HSVColor.fromAHSV(1, _hue, _sat, _val).toColor();
    final cleanHex = colorToHex(c).replaceFirst('#', '').toUpperCase();
    setState(() {
      _color = c;
      _hex.value = TextEditingValue(
        text: cleanHex,
        selection: TextSelection.collapsed(offset: cleanHex.length),
      );
    });
  }

  void _pickFromWheel(Offset p) {
    const r = _wheelSize / 2.0;
    final dx = p.dx - r;
    final dy = p.dy - r;
    _hue = (math.atan2(dy, dx) * 180.0 / math.pi + 360.0) % 360.0;
    _sat = (math.sqrt(dx * dx + dy * dy) / r).clamp(0.0, 1.0);
    if (_val < 0.15) _val = 1.0;
    _fromHsv();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    const r = _wheelSize / 2.0;
    final rad = _hue * math.pi / 180.0;
    final thumbX = r + math.cos(rad) * _sat * r;
    final thumbY = r + math.sin(rad) * _sat * r;
    final fullBrightColor = HSVColor.fromAHSV(1.0, _hue, _sat, 1.0).toColor();

    return _buildSettingsDialog(
      context,
      maxWidth: 400,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  widget.title,
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              IconButton(
                onPressed: () => Navigator.of(context).pop(),
                icon: const Icon(Icons.close_rounded, size: 20),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Center(
            child: RepaintBoundary(
              child: SizedBox.square(
                dimension: _wheelSize,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onPanDown: (d) => _pickFromWheel(d.localPosition),
                  onPanUpdate: (d) => _pickFromWheel(d.localPosition),
                  child: Stack(
                    clipBehavior: Clip.none,
                    children: [
                      Positioned.fill(
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            gradient: const SweepGradient(
                              colors: _wheelHueColors,
                            ),
                            border: Border.all(
                              color: ink.withValues(alpha: 0.16),
                            ),
                          ),
                          child: DecoratedBox(
                            decoration: const BoxDecoration(
                              shape: BoxShape.circle,
                              gradient: RadialGradient(
                                colors: [Colors.white, Color(0x00FFFFFF)],
                              ),
                            ),
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: Colors.black.withValues(
                                  alpha: (1.0 - _val).clamp(0.0, 0.92),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        left: thumbX - 12,
                        top: thumbY - 12,
                        child: IgnorePointer(
                          child: Container(
                            width: 24,
                            height: 24,
                            decoration: BoxDecoration(
                              color: _color,
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: Colors.white,
                                width: 2.5,
                              ),
                              boxShadow: const [
                                BoxShadow(
                                  color: Colors.black54,
                                  blurRadius: 6,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 14),
          SizedBox(
            height: 24,
            child: LayoutBuilder(
              builder: (context, c) {
                final w = math.max(1.0, c.maxWidth);
                void setValAt(Offset p) {
                  _val = (p.dx / w).clamp(0.08, 1.0);
                  _fromHsv();
                }

                final vx = _val.clamp(0.0, 1.0) * w;
                return GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onPanDown: (d) => setValAt(d.localPosition),
                  onPanUpdate: (d) => setValAt(d.localPosition),
                  child: Stack(
                    alignment: Alignment.centerLeft,
                    children: [
                      Container(
                        height: 14,
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(999),
                          gradient: LinearGradient(
                            colors: [
                              const Color(0xFF141418),
                              fullBrightColor,
                            ],
                          ),
                          border: Border.all(
                            color: ink.withValues(alpha: 0.14),
                          ),
                        ),
                      ),
                      Positioned(
                        left: (vx - 11).clamp(0.0, math.max(0.0, w - 22)),
                        child: IgnorePointer(
                          child: Container(
                            width: 22,
                            height: 22,
                            decoration: BoxDecoration(
                              color: _color,
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: Colors.white,
                                width: 2.4,
                              ),
                              boxShadow: const [
                                BoxShadow(
                                  color: Colors.black54,
                                  blurRadius: 4,
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: _color,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: cs.outlineVariant.withValues(alpha: 0.45),
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: TextField(
                  controller: _hex,
                  inputFormatters: [
                    FilteringTextInputFormatter.allow(
                      RegExp(r'[#0-9a-fA-F]'),
                    ),
                    LengthLimitingTextInputFormatter(7),
                  ],
                  decoration: InputDecoration(
                    prefixText: '#',
                    labelText: 'HEX',
                    isDense: true,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(14),
                      borderSide: BorderSide(color: _color, width: 1.8),
                    ),
                  ),
                  onChanged: (raw) {
                    final clean = raw.replaceFirst('#', '').trim();
                    final parsed = parseHexColor('#$clean');
                    if (parsed != null) {
                      final hsv = HSVColor.fromColor(parsed);
                      setState(() {
                        _color = parsed;
                        _hue = hsv.hue;
                        _sat = hsv.saturation;
                        _val = hsv.value;
                      });
                    }
                  },
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filledTonal(
                tooltip: tr('Пипетка'),
                onPressed: () async {
                  try {
                    final picked = await openScreenOrImagePipette(
                      context,
                      initial: _color,
                    );
                    if (picked != null && mounted) {
                      final hsv = HSVColor.fromColor(picked);
                      final hex = colorToHex(picked)
                          .replaceFirst('#', '')
                          .toUpperCase();
                      setState(() {
                        _color = picked;
                        _hue = hsv.hue;
                        _sat = hsv.saturation;
                        _val = hsv.value;
                        _hex.value = TextEditingValue(
                          text: hex,
                          selection: TextSelection.collapsed(offset: hex.length),
                        );
                      });
                    }
                  } catch (_) {}
                },
                icon: const Icon(Icons.colorize_rounded, size: 18),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: Text(tr('Отмена')),
              ),
              const SizedBox(width: 8),
              FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: _color,
                  foregroundColor: contrastingOnColor(_color),
                ),
                onPressed: () => Navigator.of(context).pop(_color),
                child: Text(tr('Применить')),
              ),
            ],
          ),
        ],
        ),
      ),
    );
  }
}

class DesktopKeybindsDialog extends StatefulWidget {
  const DesktopKeybindsDialog({super.key, this.onQuitApp});

  final VoidCallback? onQuitApp;

  @override
  State<DesktopKeybindsDialog> createState() => _DesktopKeybindsDialogState();
}

sealed class _KeybindCaptureTarget {
  const _KeybindCaptureTarget();
}

class _GlobalCaptureTarget extends _KeybindCaptureTarget {
  const _GlobalCaptureTarget(this.action);
  final GlobalHotkeyAction action;

  @override
  bool operator ==(Object other) =>
      other is _GlobalCaptureTarget && other.action == action;

  @override
  int get hashCode => action.hashCode;
}

class _LocalCaptureTarget extends _KeybindCaptureTarget {
  const _LocalCaptureTarget(this.action);
  final LocalHotkeyAction action;

  @override
  bool operator ==(Object other) =>
      other is _LocalCaptureTarget && other.action == action;

  @override
  int get hashCode => action.hashCode;
}

class _DesktopKeybindsDialogState extends State<DesktopKeybindsDialog> {
  _KeybindCaptureTarget? _capturing;
  bool _handlerInstalled = false;
  bool _nativeSuspended = false;

  bool get _isDesktopNative =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux);

  @override
  void initState() {
    super.initState();
    unawaited(DesktopLocalHotkeys.instance.ensureLoaded());
  }

  @override
  void dispose() {
    _stopCapture(restoreNative: true);
    super.dispose();
  }

  void _startCapture(_KeybindCaptureTarget target) {
    if (_capturing == target) {
      _stopCapture(restoreNative: true);
      return;
    }
    if (!_handlerInstalled) {
      HardwareKeyboard.instance.addHandler(_onCaptureKeyEvent);
      _handlerInstalled = true;
    }
    if (_isDesktopNative && !_nativeSuspended) {
      _nativeSuspended = true;
      unawaited(WinPlatformService.instance.suspendGlobalHotkeysForCapture(true));
    }
    setState(() => _capturing = target);
  }

  Future<void> _resumeNativeHotkeysIfSuspended() async {
    if (!_nativeSuspended || !_isDesktopNative) return;
    _nativeSuspended = false;
    await WinPlatformService.instance.suspendGlobalHotkeysForCapture(false);
  }

  void _stopCapture({required bool restoreNative}) {
    if (_handlerInstalled) {
      HardwareKeyboard.instance.removeHandler(_onCaptureKeyEvent);
      _handlerInstalled = false;
    }
    if (restoreNative && _nativeSuspended && _isDesktopNative) {
      _nativeSuspended = false;
      unawaited(WinPlatformService.instance.suspendGlobalHotkeysForCapture(false));
    }
    if (_capturing != null && mounted) {
      setState(() => _capturing = null);
    } else {
      _capturing = null;
    }
  }

  bool _onCaptureKeyEvent(KeyEvent event) {
    final target = _capturing;
    if (target == null) return false;
    if (event is KeyRepeatEvent) return true;
    if (event is! KeyDownEvent) return false;

    if (event.logicalKey == LogicalKeyboardKey.escape) {
      _stopCapture(restoreNative: true);
      return true;
    }
    if (isModifierOnlyKey(event.logicalKey)) {
      return true;
    }

    final hw = HardwareKeyboard.instance;
    final combo = comboFromKeyEvent(
      event,
      ctrl: hw.isControlPressed,
      alt: hw.isAltPressed,
      shift: hw.isShiftPressed,
      meta: hw.isMetaPressed,
    );
    if (combo == null) return true;

    if (target is _GlobalCaptureTarget) {
      _stopCapture(restoreNative: false);
      unawaited(() async {
        await WinPlatformService.instance.setGlobalHotkeyBinding(
          target.action,
          combo,
        );
        await _resumeNativeHotkeysIfSuspended();
      }());
    } else if (target is _LocalCaptureTarget) {
      _stopCapture(restoreNative: true);
      unawaited(DesktopLocalHotkeys.instance.setBinding(target.action, combo));
    }
    return true;
  }

  Widget _buildSectionHeader({
    required String title,
    required String subtitle,
    required Color ink,
    Widget? trailing,
  }) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: TextStyle(
                  fontFamily: 'Onest',
                  fontSize: 13.8,
                  fontWeight: FontWeight.w700,
                  letterSpacing: -0.15,
                  color: ink,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                subtitle,
                style: TextStyle(
                  fontFamily: 'Onest',
                  fontSize: 11.8,
                  fontWeight: FontWeight.w400,
                  color: ink.withValues(alpha: 0.56),
                ),
              ),
            ],
          ),
        ),
        if (trailing != null) ...[
          const SizedBox(width: 12),
          trailing,
        ],
      ],
    );
  }

  Widget _buildBindRow({
    required Key rowKey,
    required String label,
    required DesktopHotkeyCombo? combo,
    required bool capturing,
    required bool enabled,
    required bool osConflict,
    required VoidCallback onTapCapture,
    required VoidCallback? onClear,
    required bool isDark,
    required Color ink,
    required Color accent,
  }) {
    return Padding(
      key: rowKey,
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Opacity(
        opacity: enabled ? 1.0 : 0.55,
        child: Row(
          children: [
            Expanded(
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onTapCapture,
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          label,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: 'Onest',
                            fontSize: 13.2,
                            fontWeight: FontWeight.w500,
                            color: ink.withValues(alpha: 0.88),
                          ),
                        ),
                      ),
                      if (osConflict) ...[
                        const SizedBox(width: 8),
                        Tooltip(
                          message: tr('Комбинация занята другой программой или Windows'),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 7,
                              vertical: 2.5,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xFFFF9800).withValues(
                                alpha: isDark ? 0.16 : 0.14,
                              ),
                              borderRadius: BorderRadius.circular(6),
                              border: Border.all(
                                color: const Color(0xFFFF9800).withValues(
                                  alpha: isDark ? 0.44 : 0.50,
                                ),
                                width: 1,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                const Icon(
                                  Icons.warning_amber_rounded,
                                  size: 12,
                                  color: Color(0xFFFF9800),
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  tr('Занято системой'),
                                  style: TextStyle(
                                    fontFamily: 'Onest',
                                    fontSize: 10.8,
                                    fontWeight: FontWeight.w600,
                                    color: isDark
                                        ? const Color(0xFFFFB74D)
                                        : const Color(0xFFE65100),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(width: 10),
            _InteractiveKeycapChip(
              label: capturing
                  ? tr('Нажмите клавишу…')
                  : (combo?.label ?? tr('Не назначено')),
              capturing: capturing,
              empty: !capturing && combo == null,
              conflict: osConflict,
              isDark: isDark,
              ink: ink,
              accent: accent,
              onTap: onTapCapture,
            ),
            if (combo != null && !capturing) ...[
              const SizedBox(width: 6),
              Tooltip(
                message: tr('Очистить'),
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: Material(
                    color: ink.withValues(alpha: isDark ? 0.06 : 0.05),
                    shape: const CircleBorder(),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      customBorder: const CircleBorder(),
                      onTap: onClear,
                      child: SizedBox.square(
                        dimension: 24,
                        child: Center(
                          child: Icon(
                            Icons.close_rounded,
                            size: 13.5,
                            color: ink.withValues(alpha: 0.65),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ] else
              const SizedBox(width: 30),
          ],
        ),
      ),
    );
  }

  Widget _buildResetButton({
    required Key buttonKey,
    required VoidCallback onPressed,
    required bool isDark,
    required Color ink,
  }) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: Material(
        color: ink.withValues(alpha: isDark ? 0.06 : 0.055),
        shape: const StadiumBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: buttonKey,
          onTap: onPressed,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5.5),
            child: Text(
              tr('Сбросить по умолчанию'),
              style: TextStyle(
                fontFamily: 'Onest',
                fontSize: 11.6,
                fontWeight: FontWeight.w600,
                color: ink.withValues(alpha: 0.78),
              ),
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final ink = isDark ? Colors.white : const Color(0xFF101012);
    final hairline = ink.withValues(alpha: isDark ? 0.08 : 0.09);
    final sectionBg = isDark
        ? Colors.white.withValues(alpha: 0.035)
        : Colors.black.withValues(alpha: 0.025);
    final accent = theme.colorScheme.primary;
    final winSvc = WinPlatformService.instance;
    final localSvc = DesktopLocalHotkeys.instance;

    return _buildSettingsDialog(
      context,
      maxWidth: 548,
      maxHeight: 680,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              PolyMinimalIcon(
                PolyIconKind.keyboard,
                size: 18,
                color: ink.withValues(alpha: 0.74),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  tr('Горячие клавиши'),
                  style: TextStyle(
                    fontFamily: 'Onest',
                    fontSize: 17.5,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.3,
                    color: ink,
                  ),
                ),
              ),
              Material(
                color: ink.withValues(alpha: isDark ? 0.06 : 0.05),
                shape: const CircleBorder(),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  customBorder: const CircleBorder(),
                  onTap: () => Navigator.of(context).pop(),
                  child: SizedBox.square(
                    dimension: 30,
                    child: Center(
                      child: Icon(
                        Icons.close_rounded,
                        size: 16,
                        color: ink.withValues(alpha: 0.72),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
          if (_capturing != null) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
              decoration: BoxDecoration(
                color: accent.withValues(alpha: isDark ? 0.16 : 0.11),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(
                  color: accent.withValues(alpha: isDark ? 0.45 : 0.40),
                ),
              ),
              child: Row(
                children: [
                  Icon(Icons.keyboard_rounded, size: 15, color: accent),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      tr('Нажмите любую клавишу или комбинацию (Esc — отмена)'),
                      style: TextStyle(
                        fontFamily: 'Onest',
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: ink.withValues(alpha: 0.92),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 14),
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // ── Global Hotkeys Section ─────────────────────────
                  Container(
                    padding: const EdgeInsets.fromLTRB(14, 13, 14, 12),
                    decoration: BoxDecoration(
                      color: sectionBg,
                      borderRadius: BorderRadius.circular(13),
                      border: Border.all(color: hairline, width: 1),
                    ),
                    child: ValueListenableBuilder<bool>(
                      valueListenable: winSvc.globalHotkeys,
                      builder: (_, enabled, _) => ValueListenableBuilder<
                          Map<GlobalHotkeyAction, DesktopHotkeyCombo?>>(
                        valueListenable: winSvc.globalHotkeyBindings,
                        builder: (_, bindings, _) => ValueListenableBuilder<
                            Map<GlobalHotkeyAction, bool>>(
                          valueListenable: winSvc.globalHotkeyStatus,
                          builder: (_, statusMap, _) => Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              _buildSectionHeader(
                                title: tr('Глобальные клавиши (работают вне окна)'),
                                subtitle: tr(
                                  'Работают даже когда окно свёрнуто или неактивно',
                                ),
                                ink: ink,
                                trailing: PolySettingsSwitch(
                                  key: const Key('global_hotkeys_master_switch'),
                                  value: enabled,
                                  onChanged: (v) {
                                    _stopCapture(restoreNative: false);
                                    unawaited(() async {
                                      await _resumeNativeHotkeysIfSuspended();
                                      await winSvc.setGlobalHotkeys(v);
                                    }());
                                  },
                                ),
                              ),
                              const SizedBox(height: 10),
                              Container(height: 1, color: hairline),
                              for (var i = 0;
                                  i < GlobalHotkeyAction.values.length;
                                  i++) ...[
                                if (i > 0) Container(height: 1, color: hairline),
                                Builder(
                                  builder: (_) {
                                    final action = GlobalHotkeyAction.values[i];
                                    final combo = bindings[action];
                                    final target = _GlobalCaptureTarget(action);
                                    final conflict = enabled &&
                                        combo != null &&
                                        statusMap[action] == false;
                                    return _buildBindRow(
                                      rowKey: Key('global_bind_${action.id}'),
                                      label: tr(action.ruLabel),
                                      combo: combo,
                                      capturing: _capturing == target,
                                      enabled: enabled,
                                      osConflict: conflict,
                                      onTapCapture: () => _startCapture(target),
                                      onClear: () {
                                        _stopCapture(restoreNative: false);
                                        unawaited(() async {
                                          await _resumeNativeHotkeysIfSuspended();
                                          await winSvc.setGlobalHotkeyBinding(
                                            action,
                                            null,
                                          );
                                        }());
                                      },
                                      isDark: isDark,
                                      ink: ink,
                                      accent: accent,
                                    );
                                  },
                                ),
                              ],
                              const SizedBox(height: 8),
                              Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      tr('Медиа-клавиши клавиатуры работают автоматически'),
                                      style: TextStyle(
                                        fontFamily: 'Onest',
                                        fontSize: 11.2,
                                        color: ink.withValues(alpha: 0.48),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  _buildResetButton(
                                    buttonKey: const Key(
                                      'global_hotkeys_reset_btn',
                                    ),
                                    onPressed: () {
                                      _stopCapture(restoreNative: false);
                                      unawaited(() async {
                                        await _resumeNativeHotkeysIfSuspended();
                                        await winSvc
                                            .resetGlobalHotkeyBindings();
                                      }());
                                    },
                                    isDark: isDark,
                                    ink: ink,
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  // ── In-App Hotkeys Section ─────────────────────────
                  Container(
                    padding: const EdgeInsets.fromLTRB(14, 13, 14, 12),
                    decoration: BoxDecoration(
                      color: sectionBg,
                      borderRadius: BorderRadius.circular(13),
                      border: Border.all(color: hairline, width: 1),
                    ),
                    child: ValueListenableBuilder<
                        Map<LocalHotkeyAction, DesktopHotkeyCombo?>>(
                      valueListenable: localSvc.bindings,
                      builder: (_, bindings, _) => Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          _buildSectionHeader(
                            title: tr('В окне приложения'),
                            subtitle: tr('Нажмите на клавишу, чтобы переназначить'),
                            ink: ink,
                            trailing: _buildResetButton(
                              buttonKey: const Key('local_hotkeys_reset_btn'),
                              onPressed: () {
                                _stopCapture(restoreNative: true);
                                unawaited(localSvc.resetDefaults());
                              },
                              isDark: isDark,
                              ink: ink,
                            ),
                          ),
                          const SizedBox(height: 10),
                          Container(height: 1, color: hairline),
                          for (var i = 0;
                              i < LocalHotkeyAction.values.length;
                              i++) ...[
                            if (i > 0) Container(height: 1, color: hairline),
                            Builder(
                              builder: (_) {
                                final action = LocalHotkeyAction.values[i];
                                final combo = bindings[action];
                                final target = _LocalCaptureTarget(action);
                                return _buildBindRow(
                                  rowKey: Key('local_bind_${action.id}'),
                                  label: tr(action.ruLabel),
                                  combo: combo,
                                  capturing: _capturing == target,
                                  enabled: true,
                                  osConflict: false,
                                  onTapCapture: () => _startCapture(target),
                                  onClear: () {
                                    _stopCapture(restoreNative: true);
                                    unawaited(
                                      localSvc.setBinding(action, null),
                                    );
                                  },
                                  isDark: isDark,
                                  ink: ink,
                                  accent: accent,
                                );
                              },
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  if (_isDesktopNative) ...[
                    const SizedBox(height: 14),
                    Container(
                      padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                      decoration: BoxDecoration(
                        color: sectionBg,
                        borderRadius: BorderRadius.circular(13),
                        border: Border.all(color: hairline, width: 1),
                      ),
                      child: ListenableBuilder(
                        listenable: Listenable.merge([
                          winSvc.closeToTray,
                          winSvc.closeAction,
                        ]),
                        builder: (_, _) {
                          final trayOn = winSvc.closeToTray.value;
                          final miniOnClose =
                              winSvc.closeAction.value ==
                              DesktopCloseAction.miniPlayer;
                          return Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _buildSectionHeader(
                                title: tr('Сворачивать в трей при закрытии'),
                                subtitle: tr(
                                  'Музыка продолжит играть в фоне при нажатии на крестик',
                                ),
                                ink: ink,
                                trailing: PolySettingsSwitch(
                                  key: const Key('close_to_tray_switch'),
                                  value: trayOn,
                                  onChanged: (v) {
                                    tick();
                                    unawaited(winSvc.setCloseToTray(v));
                                  },
                                ),
                              ),
                              Padding(
                                padding: const EdgeInsets.symmetric(vertical: 10),
                                child: Divider(height: 1, thickness: 1, color: hairline),
                              ),
                              _buildSectionHeader(
                                title: tr('Мини-плеер при закрытии'),
                                subtitle: tr(
                                  'При нажатии на крестик окно превращается в компактный мини-плеер поверх окон и игр',
                                ),
                                ink: ink,
                                trailing: PolySettingsSwitch(
                                  key: const Key('close_to_mini_player_switch'),
                                  value: miniOnClose,
                                  onChanged: (v) {
                                    tick();
                                    unawaited(
                                      winSvc.setCloseAction(
                                        v
                                            ? DesktopCloseAction.miniPlayer
                                            : DesktopCloseAction.tray,
                                      ),
                                    );
                                  },
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              if (widget.onQuitApp != null)
                Material(
                  color: const Color(0xFFE25C5C).withValues(
                    alpha: isDark ? 0.12 : 0.10,
                  ),
                  shape: StadiumBorder(
                    side: BorderSide(
                      color: const Color(0xFFE25C5C).withValues(alpha: 0.30),
                      width: 1,
                    ),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () {
                      _stopCapture(restoreNative: true);
                      widget.onQuitApp?.call();
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 8,
                      ),
                      child: Text(
                        tr('Выйти из приложения'),
                        style: const TextStyle(
                          fontFamily: 'Onest',
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFFE25C5C),
                        ),
                      ),
                    ),
                  ),
                ),
              const Spacer(),
              Material(
                color: isDark ? Colors.white : const Color(0xFF101012),
                shape: const StadiumBorder(),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: () => Navigator.of(context).pop(),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 9,
                    ),
                    child: Text(
                      tr('Закрыть'),
                      style: TextStyle(
                        fontFamily: 'Onest',
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: isDark ? Colors.black : Colors.white,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _InteractiveKeycapChip extends StatefulWidget {
  const _InteractiveKeycapChip({
    required this.label,
    required this.capturing,
    required this.empty,
    required this.conflict,
    required this.isDark,
    required this.ink,
    required this.accent,
    required this.onTap,
  });

  final String label;
  final bool capturing;
  final bool empty;
  final bool conflict;
  final bool isDark;
  final Color ink;
  final Color accent;
  final VoidCallback onTap;

  @override
  State<_InteractiveKeycapChip> createState() => _InteractiveKeycapChipState();
}

class _InteractiveKeycapChipState extends State<_InteractiveKeycapChip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final bg = widget.capturing
        ? widget.accent.withValues(alpha: widget.isDark ? 0.22 : 0.14)
        : (_hovered
            ? (widget.isDark
                ? Colors.white.withValues(alpha: 0.11)
                : Colors.black.withValues(alpha: 0.06))
            : (widget.isDark
                ? Colors.white.withValues(alpha: 0.055)
                : Colors.white));
    final border = widget.capturing
        ? widget.accent.withValues(alpha: 0.85)
        : (widget.conflict
            ? const Color(0xFFFF9800).withValues(alpha: 0.65)
            : (_hovered
                ? widget.ink.withValues(alpha: widget.isDark ? 0.30 : 0.28)
                : widget.ink.withValues(alpha: widget.isDark ? 0.14 : 0.13)));
    final textColor = widget.capturing
        ? (widget.isDark ? Colors.white : widget.accent)
        : (widget.empty
            ? widget.ink.withValues(alpha: 0.42)
            : widget.ink.withValues(alpha: 0.92));

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(7),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: widget.onTap,
          borderRadius: BorderRadius.circular(7),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            constraints: const BoxConstraints(minWidth: 74),
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(7),
              border: Border.all(
                color: border,
                width: widget.capturing ? 1.4 : 1,
              ),
            ),
            child: Text(
              widget.label,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: widget.capturing || widget.empty ? 11.4 : 11.8,
                fontWeight: FontWeight.w600,
                fontFamily: widget.capturing || widget.empty ? 'Onest' : 'monospace',
                color: textColor,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DesktopWasapiDialog extends StatelessWidget {
  const _DesktopWasapiDialog({
    required this.title,
    required this.devices,
    required this.selectedName,
    required this.onSelect,
  });

  final String title;
  final List<String> devices;
  final String? selectedName;
  final Future<void> Function(String?) onSelect;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final options = <String?>[null, ...devices];
    return _buildSettingsDialog(
      context,
      maxWidth: 480,
      maxHeight: 520,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
              Row(
                children: [
                  const Icon(Icons.speaker_rounded, size: 20),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      title,
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded, size: 20),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: options.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 6),
                  itemBuilder: (_, i) {
                    final name = options[i];
                    final active = name == selectedName;
                    return InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: () async {
                        try {
                          await onSelect(name);
                        } finally {
                          if (context.mounted) Navigator.of(context).pop();
                        }
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 12,
                        ),
                        decoration: BoxDecoration(
                          color: active
                              ? cs.primary.withValues(alpha: isDark ? 0.16 : 0.10)
                              : ink.withValues(alpha: isDark ? 0.04 : 0.035),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: active
                                ? cs.primary.withValues(alpha: 0.6)
                                : ink.withValues(alpha: isDark ? 0.09 : 0.11),
                          ),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                name ?? tr('Системное по умолчанию'),
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            if (active)
                              Icon(Icons.check_rounded, color: cs.primary),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
    );
  }
}

class _DesktopPrivacyDialog extends StatefulWidget {
  const _DesktopPrivacyDialog();

  @override
  State<_DesktopPrivacyDialog> createState() => _DesktopPrivacyDialogState();
}

class _DesktopPrivacyDialogState extends State<_DesktopPrivacyDialog> {
  bool _loading = true;
  bool _saving = false;
  ProfilePrivacy _priv = const ProfilePrivacy();
  NotifyPrefs? _notify;
  Friends _friends = Friends(const [], const [], const []);

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (_inWidgetTest) {
      setState(() => _loading = false);
      return;
    }
    try {
      final p = await loadPrivacy();
      NotifyPrefs? np;
      try {
        np = await loadNotifyPrefs();
      } catch (_) {}
      Friends fr = Friends(const [], const [], const []);
      try {
        fr = await loadFriends();
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _priv = p;
        _notify = np;
        _friends = fr;
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      await savePrivacy(_priv);
      if (_notify != null) {
        await saveNotifyPrefs(_notify!);
      }
      if (!mounted) return;
      Navigator.of(context).pop();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${tr('Ошибка')}: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Widget _visRow(String label, Vis value, ValueChanged<Vis> onChanged) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Expanded(child: Text(label, style: const TextStyle(fontSize: 13.5))),
          _SegmentedPills<Vis>(
            value: value,
            options: [
              (value: Vis.everyone, label: tr('Все'), icon: null),
              (value: Vis.friends, label: tr('Друзья'), icon: null),
              (value: Vis.nobody, label: tr('Никто'), icon: null),
            ],
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return _buildSettingsDialog(
      context,
      maxWidth: 560,
      maxHeight: 640,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
              Row(
                children: [
                  const Icon(Icons.lock_person_rounded, size: 20),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      tr('Настройки приватности'),
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded, size: 20),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              if (_loading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 40),
                  child: Center(child: PolyLiquidLoader()),
                )
              else
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _visRow(
                          tr('Статус активности'),
                          _priv.activity,
                          (v) => setState(
                            () => _priv = _priv.copyWith(activity: v),
                          ),
                        ),
                        _visRow(
                          tr('Статистика'),
                          _priv.stats,
                          (v) => setState(
                            () => _priv = _priv.copyWith(stats: v),
                          ),
                        ),
                        _visRow(
                          tr('Витрина'),
                          _priv.showcase,
                          (v) => setState(
                            () => _priv = _priv.copyWith(showcase: v),
                          ),
                        ),
                        _visRow(
                          tr('Плейлисты'),
                          _priv.playlists,
                          (v) => setState(
                            () => _priv = _priv.copyWith(playlists: v),
                          ),
                        ),
                        _visRow(
                          tr('Друзья и подписки'),
                          _priv.social,
                          (v) => setState(
                            () => _priv = _priv.copyWith(social: v),
                          ),
                        ),
                        _visRow(
                          tr('Подписки на артистов'),
                          _priv.follows,
                          (v) => setState(
                            () => _priv = _priv.copyWith(follows: v),
                          ),
                        ),
                        _visRow(
                          tr('Комментарии'),
                          _priv.comments,
                          (v) => setState(
                            () => _priv = _priv.copyWith(comments: v),
                          ),
                        ),
                        _visRow(
                          tr('Дата регистрации'),
                          _priv.joined,
                          (v) => setState(
                            () => _priv = _priv.copyWith(joined: v),
                          ),
                        ),
                        if (_notify != null) ...[
                          const SizedBox(height: 12),
                          Divider(
                            color: Theme.of(context)
                                .colorScheme
                                .onSurface
                                .withValues(alpha: 0.10),
                          ),
                          const SizedBox(height: 10),
                          Text(
                            tr('Приглашения в совместное прослушивание'),
                            style: const TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 8),
                          _SegmentedPills<String>(
                            value: _notify!.lobbyInvitePrivacy,
                            options: [
                              (
                                value: 'friends',
                                label: tr('Друзья'),
                                icon: null
                              ),
                              (
                                value: 'exceptions',
                                label: tr('Исключения'),
                                icon: null
                              ),
                              (value: 'nobody', label: tr('Никто'), icon: null),
                            ],
                            onChanged: (mode) => setState(
                              () => _notify!.lobbyInvitePrivacy = mode,
                            ),
                          ),
                          if (_notify!.lobbyInvitePrivacy == 'exceptions') ...[
                            const SizedBox(height: 10),
                            _SegmentedPills<String>(
                              value: _notify!.lobbyInviteExceptions.mode,
                              options: [
                                (
                                  value: 'disallow',
                                  label: tr('Все, кроме'),
                                  icon: null
                                ),
                                (
                                  value: 'allow',
                                  label: tr('Только выбранные'),
                                  icon: null
                                ),
                              ],
                              onChanged: (m) => setState(
                                () => _notify!.lobbyInviteExceptions.mode = m,
                              ),
                            ),
                            if (_friends.friends.isNotEmpty) ...[
                              const SizedBox(height: 10),
                              Wrap(
                                spacing: 6,
                                runSpacing: 6,
                                children: [
                                  for (final f in _friends.friends)
                                    FilterChip(
                                      label: Text(
                                        f.name.isNotEmpty
                                            ? f.name
                                            : '@${f.username ?? f.id}',
                                      ),
                                      selected: _notify!
                                          .lobbyInviteExceptions.userIds
                                          .contains(f.id),
                                      onSelected: (sel) {
                                        final set = {
                                          ..._notify!
                                              .lobbyInviteExceptions.userIds,
                                        };
                                        if (sel) {
                                          set.add(f.id);
                                        } else {
                                          set.remove(f.id);
                                        }
                                        setState(() {
                                          _notify!.lobbyInviteExceptions.userIds =
                                              set.toList();
                                        });
                                      },
                                    ),
                                ],
                              ),
                            ],
                          ],
                        ],
                      ],
                    ),
                  ),
                ),
              const SizedBox(height: 14),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text(tr('Отмена')),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _loading || _saving ? null : _save,
                    child: Text(_saving ? tr('Сохранение...') : tr('Сохранить')),
                  ),
                ],
              ),
            ],
          ),
    );
  }
}

class _DesktopFriendsDialog extends StatefulWidget {
  const _DesktopFriendsDialog({required this.onOpenUser});

  final ValueChanged<String> onOpenUser;

  @override
  State<_DesktopFriendsDialog> createState() => _DesktopFriendsDialogState();
}

class _DesktopFriendsDialogState extends State<_DesktopFriendsDialog> {
  final TextEditingController _search = TextEditingController();
  Friends _friends = Friends(const [], const [], const []);
  List<ProfileUser> _results = const [];
  final Set<int> _busyIds = <int>{};
  int _searchSeq = 0;
  bool _loading = true;
  bool _searching = false;
  Timer? _debounce;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _search.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_inWidgetTest) {
      setState(() => _loading = false);
      return;
    }
    try {
      final fr = await loadFriends();
      if (!mounted) return;
      setState(() {
        _friends = fr;
        _loading = false;
      });
    } catch (_) {
      if (mounted) setState(() => _loading = false);
    }
  }

  void _onQueryChanged(String q) {
    _debounce?.cancel();
    final trimmed = q.trim();
    final seq = ++_searchSeq;
    if (trimmed.isEmpty) {
      setState(() {
        _results = const [];
        _searching = false;
      });
      return;
    }
    if (_inWidgetTest) return;
    _debounce = Timer(const Duration(milliseconds: 280), () async {
      if (!mounted || seq != _searchSeq) return;
      setState(() => _searching = true);
      try {
        final list = await searchPeople(trimmed);
        if (!mounted || seq != _searchSeq) return;
        setState(() => _results = list);
      } catch (_) {
      } finally {
        if (mounted && seq == _searchSeq) {
          setState(() => _searching = false);
        }
      }
    });
  }

  Future<void> _runFriendAction(
    ProfileUser u,
    Future<void> Function() action,
  ) async {
    if (_busyIds.contains(u.id)) return;
    setState(() => _busyIds.add(u.id));
    try {
      await action();
      invalidateProfileCache();
      profileVersion.value++;
      if (!mounted) return;
      await _load();
    } catch (e) {
      if (mounted) {
        final msg = e is ApiException && e.code != 'network'
            ? e.message
            : tr('Не получилось — проверь интернет');
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(msg)),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _busyIds.remove(u.id));
      } else {
        _busyIds.remove(u.id);
      }
    }
  }

  String _targetOf(ProfileUser u) =>
      (u.username != null && u.username!.isNotEmpty) ? u.username! : 'id:${u.id}';

  Widget _userTile(ProfileUser u, Widget action) {
    final cs = Theme.of(context).colorScheme;
    final name = u.name.isNotEmpty ? u.name : '@${u.username ?? u.id}';
    final subtitle =
        (u.username != null && u.username!.isNotEmpty) ? '@${u.username}' : '';
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: _UserAvatarCircle(url: u.avatarUrl, name: name, size: 36),
      title: Row(
        children: [
          Flexible(child: Text(name, overflow: TextOverflow.ellipsis)),
          if (u.tester) ...[const SizedBox(width: 6), const BetaBadge()],
        ],
      ),
      subtitle: subtitle.isNotEmpty
          ? Text(
              subtitle,
              style: TextStyle(
                fontSize: 12,
                color: cs.onSurfaceVariant,
              ),
            )
          : null,
      trailing: action,
      onTap: () => widget.onOpenUser(_targetOf(u)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return _buildSettingsDialog(
      context,
      maxWidth: 500,
      maxHeight: 580,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
              Row(
                children: [
                  const Icon(Icons.group_rounded, size: 20),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      tr('Друзья и заявки'),
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close_rounded, size: 20),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _search,
                onChanged: _onQueryChanged,
                decoration: InputDecoration(
                  hintText: tr('Поиск по @username или имени...'),
                  prefixIcon: const Icon(Icons.search_rounded, size: 18),
                  isDense: true,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              if (_loading || _searching)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 28),
                  child: Center(child: PolyLiquidLoader()),
                )
              else
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      if (_search.text.trim().isNotEmpty) ...[
                        if (_results.isEmpty)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 20),
                            child: Center(
                              child: Text(
                                tr('Никого не найдено'),
                                style: TextStyle(
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ),
                          )
                        else
                          for (final u in _results)
                            _userTile(
                              u,
                              FilledButton.tonal(
                                onPressed: _busyIds.contains(u.id)
                                    ? null
                                    : () => _runFriendAction(
                                          u,
                                          () => Api.instance
                                              .addFriend(_targetOf(u)),
                                        ),
                                child: Text(tr('Добавить')),
                              ),
                            ),
                      ] else ...[
                        if (_friends.incoming.isNotEmpty) ...[
                          Text(
                            tr('Входящие заявки'),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                          for (final u in _friends.incoming)
                            _userTile(
                              u,
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  FilledButton.tonal(
                                    onPressed: _busyIds.contains(u.id)
                                        ? null
                                        : () => _runFriendAction(
                                              u,
                                              () => Api.instance
                                                  .addFriend(_targetOf(u)),
                                            ),
                                    child: Text(tr('Принять')),
                                  ),
                                  const SizedBox(width: 4),
                                  IconButton(
                                    tooltip: tr('Отклонить'),
                                    onPressed: _busyIds.contains(u.id)
                                        ? null
                                        : () => _runFriendAction(
                                              u,
                                              () => Api.instance
                                                  .removeFriend(_targetOf(u)),
                                            ),
                                    icon: const Icon(Icons.close_rounded),
                                  ),
                                ],
                              ),
                            ),
                          const SizedBox(height: 8),
                        ],
                        if (_friends.friends.isNotEmpty) ...[
                          Text(
                            tr('Друзья'),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                          for (final u in _friends.friends)
                            _userTile(
                              u,
                              TextButton(
                                onPressed: _busyIds.contains(u.id)
                                    ? null
                                    : () => _runFriendAction(
                                          u,
                                          () => Api.instance
                                              .removeFriend(_targetOf(u)),
                                        ),
                                child: Text(tr('Удалить')),
                              ),
                            ),
                        ] else if (_friends.incoming.isEmpty)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 28),
                            child: Center(
                              child: Text(
                                tr('У вас пока нет друзей'),
                                style: TextStyle(
                                  color: cs.onSurfaceVariant,
                                ),
                              ),
                            ),
                          ),
                      ],
                    ],
                  ),
                ),
            ],
          ),
    );
  }
}

class _UserAvatarCircle extends StatelessWidget {
  const _UserAvatarCircle({
    required this.url,
    required this.name,
    required this.size,
  });

  final String? url;
  final String name;
  final double size;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final trimmed = name.trim();
    final letter = trimmed.isNotEmpty
        ? String.fromCharCode(trimmed.runes.first).toUpperCase()
        : '?';
    Widget fallback() => Container(
          width: size,
          height: size,
          color: cs.primary.withValues(alpha: 0.2),
          alignment: Alignment.center,
          child: Text(
            letter,
            style: TextStyle(
              fontWeight: FontWeight.w700,
              color: cs.primary,
            ),
          ),
        );

    return ClipOval(
      child: (url != null && url!.isNotEmpty && !_inWidgetTest)
          ? Image(
              image: artProvider(url!, size: size),
              width: size,
              height: size,
              fit: BoxFit.cover,
              gaplessPlayback: true,
              errorBuilder: (_, _, _) => fallback(),
            )
          : fallback(),
    );
  }
}

class _DesktopFeedbackSection extends StatelessWidget {
  const _DesktopFeedbackSection({this.highlight = false});

  final bool highlight;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: appLang,
      builder: (context, _, _) => ValueListenableBuilder<Account?>(
        valueListenable: Api.instance.account,
        builder: (context, _, _) {
          final isDark = Theme.of(context).brightness == Brightness.dark;
          final ink =
              isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
          final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.62);
          final ink3 = ink.withValues(alpha: isDark ? 0.34 : 0.42);
          final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.11);
          final signedIn = Api.instance.signedIn;

          return AnimatedContainer(
            duration: const Duration(milliseconds: 260),
            curve: Curves.easeOutCubic,
            padding: highlight ? const EdgeInsets.all(12) : EdgeInsets.zero,
            decoration: highlight
                ? BoxDecoration(
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: ink.withValues(alpha: 0.36),
                      width: 1,
                    ),
                  )
                : null,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Text(
                    tr('Обратная связь').toUpperCase(),
                    style: TextStyle(
                      fontSize: 10.2,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 1.35,
                      color: ink3,
                    ),
                  ),
                ),
                Container(
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  decoration: BoxDecoration(
                    border: Border(
                      top: BorderSide(color: hairline, width: 1),
                      bottom: BorderSide(color: hairline, width: 1),
                    ),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        tr('Нашли баг или есть идея?'),
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w700,
                          color: ink,
                          height: 1.25,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        tr(
                          'Напишите прямо из приложения или пришлите скриншот боту — ответим лично',
                        ),
                        style: TextStyle(
                          fontSize: 12.2,
                          color: ink2,
                          height: 1.4,
                        ),
                      ),
                      const SizedBox(height: 14),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          PolySettingsButton(
                            label: tr('Сообщить о баге'),
                            primary: true,
                            onPressed: () => showDesktopFeedbackDialog(
                              context,
                              initialKind: 'bug',
                            ),
                          ),
                          PolySettingsButton(
                            label: tr('Предложить идею'),
                            onPressed: () => showDesktopFeedbackDialog(
                              context,
                              initialKind: 'idea',
                            ),
                          ),
                          if (signedIn)
                            PolySettingsButton(
                              label: tr('Мои обращения'),
                              onPressed: () => showDesktopFeedbackDialog(
                                context,
                                initialKind: 'my',
                              ),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _SettingsSearchItem {
  const _SettingsSearchItem({
    required this.title,
    required this.subtitle,
    required this.tab,
    required this.tabLabel,
    required this.icon,
    required this.keywords,
    this.subView,
    this.focusUpdates = false,
    this.focusFeedback = false,
    this.openImportDialog = false,
  });

  final String title;
  final String subtitle;
  final int tab;
  final String tabLabel;
  final PolyIconKind icon;
  final String keywords;
  final _InterfaceSubView? subView;
  final bool focusUpdates;
  final bool focusFeedback;
  final bool openImportDialog;
}

class _SettingsSearchResultRow extends StatefulWidget {
  const _SettingsSearchResultRow({
    required this.item,
    required this.isDark,
    required this.ink,
    required this.ink2,
    required this.titleWidget,
    required this.subtitleWidget,
    required this.onTap,
  });

  final _SettingsSearchItem item;
  final bool isDark;
  final Color ink;
  final Color ink2;
  final Widget titleWidget;
  final Widget subtitleWidget;
  final VoidCallback onTap;

  @override
  State<_SettingsSearchResultRow> createState() =>
      _SettingsSearchResultRowState();
}

class _SettingsSearchResultRowState extends State<_SettingsSearchResultRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final ink = widget.ink;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 13),
          decoration: BoxDecoration(
            color: _hovered
                ? ink.withValues(alpha: widget.isDark ? 0.05 : 0.04)
                : Colors.transparent,
            borderRadius: BorderRadius.circular(10),
          ),
          child: Row(
            children: [
              SizedBox(
                width: 24,
                child: Center(
                  child: PolyMinimalIcon(
                    widget.item.icon,
                    size: 17,
                    color: widget.ink2,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    widget.titleWidget,
                    const SizedBox(height: 2),
                    widget.subtitleWidget,
                  ],
                ),
              ),
              const SizedBox(width: 12),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 4,
                ),
                decoration: BoxDecoration(
                  color: ink.withValues(alpha: widget.isDark ? 0.06 : 0.045),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: ink.withValues(alpha: 0.11),
                    width: 1,
                  ),
                ),
                child: Text(
                  '${widget.item.tabLabel} →',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: widget.ink2,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DesktopDiscordRpcSettingsRows extends StatelessWidget {
  const _DesktopDiscordRpcSettingsRows({required this.ink2});

  final Color ink2;

  @override
  Widget build(BuildContext context) {
    final rpc = DiscordRpcService.instance;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.11);

    return ValueListenableBuilder<bool>(
      valueListenable: rpc.enabled,
      builder: (_, rpcOn, _) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _SettingsRow(
            key: const ValueKey('desktop_settings_discord_rpc_row'),
            icon: Icons.headphones_rounded,
            minimalIcon: PolyIconKind.together,
            iconColor: ink2,
            title: tr('Статус в Discord'),
            subtitle: tr(
              'Показывать текущий трек и обложку в профиле Discord (Rich Presence)',
            ),
            trailing: PolySettingsSwitch(
              key: const ValueKey('desktop_settings_discord_rpc_switch'),
              value: rpcOn,
              onChanged: (v) {
                tick();
                unawaited(rpc.setEnabled(v));
              },
            ),
          ),
          if (rpcOn) ...[
            Divider(height: 1, thickness: 1, color: hairline),
            ValueListenableBuilder<bool>(
              valueListenable: rpc.hideOnPause,
              builder: (_, hidePause, _) => _SettingsRow(
                key: const ValueKey('desktop_settings_discord_hide_pause_row'),
                icon: Icons.pause_circle_outline_rounded,
                minimalIcon: PolyIconKind.windowPause,
                iconColor: ink2,
                title: tr('Скрывать статус на паузе'),
                subtitle: tr(
                  'Убирать статус из Discord, когда воспроизведение остановлено',
                ),
                trailing: PolySettingsSwitch(
                  key: const ValueKey(
                    'desktop_settings_discord_hide_pause_switch',
                  ),
                  value: hidePause,
                  onChanged: (v) {
                    tick();
                    unawaited(rpc.setHideOnPause(v));
                  },
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _DesktopAutoDownloadSettingsRows extends StatefulWidget {
  const _DesktopAutoDownloadSettingsRows({required this.ink2});

  final Color ink2;

  @override
  State<_DesktopAutoDownloadSettingsRows> createState() =>
      _DesktopAutoDownloadSettingsRowsState();
}

class _DesktopAutoDownloadSettingsRowsState
    extends State<_DesktopAutoDownloadSettingsRows> {
  List<PlaylistInfo> _playlists = const [];

  @override
  void initState() {
    super.initState();
    playlistsVersion.addListener(_reloadPlaylists);
    _reloadPlaylists();
  }

  @override
  void dispose() {
    playlistsVersion.removeListener(_reloadPlaylists);
    super.dispose();
  }

  Future<void> _reloadPlaylists() async {
    if (kIsWeb) return;
    try {
      final list = await playlists();
      if (mounted) setState(() => _playlists = list);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final mgr = OfflineManager.instance;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);

    return ListenableBuilder(
      listenable: Listenable.merge([
        mgr.autoOfflineFavs,
        mgr.autoOfflinePlaylists,
        mgr.autoOfflinePlaylistIds,
        mgr.autoOfflineWifiOnly,
      ]),
      builder: (context, _) {
        final favOn = mgr.autoOfflineFavs.value;
        final plAnyOn = mgr.hasAnyPlaylistAutoDownload;
        final wifiOnly = mgr.autoOfflineWifiOnly.value;
        final isMobile =
            defaultTargetPlatform == TargetPlatform.android ||
            defaultTargetPlatform == TargetPlatform.iOS;
        final plSubtitle = formatAutoDownloadPlaylistsSubtitle(_playlists);
        final plBadge = formatAutoDownloadPlaylistsBadge(_playlists);

        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _SettingsRow(
              icon: Icons.favorite_border_rounded,
              minimalIcon: PolyIconKind.download,
              iconColor: widget.ink2,
              title: tr('Автоскачивание Любимого'),
              subtitle: tr('Скачивать треки при добавлении в Любимое'),
              trailing: PolySettingsSwitch(
                key: const ValueKey('desktop_settings_auto_fav_switch'),
                value: favOn,
                onChanged: (v) {
                  tick();
                  unawaited(mgr.setAutoOfflineFavs(v));
                },
              ),
            ),
            _SettingsRow(
              icon: Icons.playlist_add_check_rounded,
              minimalIcon: PolyIconKind.download,
              iconColor: widget.ink2,
              title: tr('Автоскачивание плейлистов'),
              subtitle: plSubtitle,
              trailing: PolySettingsSwitch(
                key: const ValueKey('desktop_settings_auto_pl_switch'),
                value: plAnyOn,
                onChanged: (v) {
                  tick();
                  unawaited(mgr.setAutoOfflinePlaylists(v));
                },
              ),
            ),
            _SettingsRow(
              key: const ValueKey('desktop_settings_auto_pl_pick'),
              icon: Icons.checklist_rounded,
              minimalIcon: PolyIconKind.library,
              iconColor: widget.ink2,
              title: tr('Выбрать плейлисты'),
              subtitle: tr('Настроить автоскачивание для отдельных плейлистов'),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (plBadge.isNotEmpty) ...[
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 9,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: ink.withValues(alpha: 0.20),
                          width: 1,
                        ),
                        color: ink.withValues(alpha: isDark ? 0.06 : 0.05),
                      ),
                      child: Text(
                        plBadge,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: ink,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  Icon(
                    Icons.chevron_right_rounded,
                    size: 18,
                    color: widget.ink2,
                  ),
                ],
              ),
              onTap: () {
                tick();
                unawaited(showAutoDownloadPlaylistsPicker(context));
              },
            ),
            if (isMobile && (favOn || plAnyOn))
              _SettingsRow(
                icon: Icons.wifi_rounded,
                minimalIcon: PolyIconKind.download,
                iconColor: widget.ink2,
                title: tr('Только по Wi-Fi'),
                subtitle: tr(
                  'Скачивать автоматически только при подключении к Wi-Fi',
                ),
                trailing: PolySettingsSwitch(
                  key: const ValueKey('desktop_settings_auto_wifi_switch'),
                  value: wifiOnly,
                  onChanged: (v) {
                    tick();
                    unawaited(mgr.setAutoOfflineWifiOnly(v));
                  },
                ),
              ),
          ],
        );
      },
    );
  }
}

class _DesktopMiniPlayerSettingsRows extends StatelessWidget {
  const _DesktopMiniPlayerSettingsRows({
    required this.ink,
    required this.ink2,
  });

  final Color ink;
  final Color ink2;

  @override
  Widget build(BuildContext context) {
    final winSvc = WinPlatformService.instance;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.11);

    return ListenableBuilder(
      listenable: Listenable.merge([
        winSvc.closeAction,
        winSvc.miniPlayerAlwaysOnTop,
        winSvc.miniPlayerGameMode,
        winSvc.miniPlayerOpacity,
        winSvc.miniPlayerActive,
      ]),
      builder: (context, _) {
        final action = winSvc.closeAction.value;
        final alwaysOnTop = winSvc.miniPlayerAlwaysOnTop.value;
        final gameMode = winSvc.miniPlayerGameMode.value;
        final opacity = winSvc.miniPlayerOpacity.value;

        Widget closeChip(DesktopCloseAction value, String label) {
          final selected = action == value;
          return GestureDetector(
            onTap: () {
              tick();
              unawaited(winSvc.setCloseAction(value));
            },
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: selected ? ink : Colors.transparent,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: selected ? ink : hairline,
                    width: 1,
                  ),
                ),
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                    color: selected
                        ? (isDark ? Colors.black : Colors.white)
                        : ink2,
                  ),
                ),
              ),
            ),
          );
        }

        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Divider(height: 1, thickness: 1, color: hairline),
            _SettingsRow(
              icon: Icons.picture_in_picture_alt_rounded,
              iconColor: ink2,
              title: tr('Мини-плеер'),
              subtitle: tr(
                'Компактный плеер поверх окон и игр (Ctrl+Alt+P)',
              ),
              trailing: PolySettingsButton(
                label: tr('Открыть'),
                onPressed: () {
                  tick();
                  unawaited(winSvc.setMiniPlayerMode(true));
                },
              ),
            ),
            Divider(height: 1, thickness: 1, color: hairline),
            _SettingsRow(
              icon: Icons.close_fullscreen_rounded,
              iconColor: ink2,
              title: tr('При закрытии окна'),
              subtitle: tr('Что делать при нажатии на крестик'),
              trailing: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  closeChip(DesktopCloseAction.tray, tr('В трей')),
                  closeChip(DesktopCloseAction.miniPlayer, tr('Мини-плеер')),
                  closeChip(DesktopCloseAction.quit, tr('Выход')),
                ],
              ),
            ),
            Divider(height: 1, thickness: 1, color: hairline),
            _SettingsRow(
              icon: Icons.push_pin_outlined,
              iconColor: ink2,
              title: tr('Поверх всех окон'),
              subtitle: tr(
                'Не скрывать мини-плеер поверх полноэкранных игр в окне',
              ),
              trailing: PolySettingsSwitch(
                value: alwaysOnTop,
                onChanged: (v) {
                  tick();
                  unawaited(winSvc.setMiniPlayerAlwaysOnTop(v));
                },
              ),
            ),
            Divider(height: 1, thickness: 1, color: hairline),
            _SettingsRow(
              icon: Icons.sports_esports_rounded,
              iconColor: ink2,
              title: tr('Игровой оверлей'),
              subtitle: tr(
                'Полупрозрачный компактный HUD; сквозные клики по Ctrl+Alt+O',
              ),
              trailing: PolySettingsSwitch(
                value: gameMode,
                onChanged: (v) {
                  tick();
                  unawaited(winSvc.setMiniPlayerGameMode(v));
                },
              ),
            ),
            if (gameMode)
              Padding(
                padding: const EdgeInsets.fromLTRB(33, 0, 4, 12),
                child: Row(
                  children: [
                    Text(
                      tr('Прозрачность'),
                      style: TextStyle(fontSize: 12, color: ink2),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 2.5,
                          thumbShape: const RoundSliderThumbShape(
                            enabledThumbRadius: 6,
                          ),
                          activeTrackColor: ink,
                          inactiveTrackColor: ink.withValues(alpha: 0.16),
                          thumbColor: ink,
                          overlayShape: SliderComponentShape.noOverlay,
                        ),
                        child: Slider(
                          value: opacity.clamp(0.40, 1.0),
                          min: 0.40,
                          max: 1.0,
                          divisions: 12,
                          onChanged: (v) =>
                              unawaited(winSvc.setMiniPlayerOpacity(v)),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    SizedBox(
                      width: 36,
                      child: Text(
                        '${(opacity * 100).round()}%',
                        textAlign: TextAlign.right,
                        style: TextStyle(
                          fontSize: 11.8,
                          fontWeight: FontWeight.w600,
                          color: ink,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }
}
