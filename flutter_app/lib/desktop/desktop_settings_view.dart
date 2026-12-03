import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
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
import '../feedback_sheet.dart';
import '../history.dart';
import '../i18n.dart';
import '../import_page.dart';
import '../main.dart';
import '../notifications.dart';
import '../profile_model.dart';
import '../profile_page.dart';
import '../profile_theme_source_card.dart';
import '../settings_page.dart';
import '../smart_wave.dart';
import '../social.dart';
import '../src/rust/api/core.dart';
import '../src/rust/api/library.dart';
import '../src/rust/api/win_audio.dart';
import '../theme.dart';
import '../updater.dart';
import '../wave_sheet.dart';
import 'desktop_dialogs.dart';
import 'desktop_motion.dart';
import 'desktop_theme_tokens.dart';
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

/// 1:1 `/desktop` M3 Dark Settings view (`V.settings`).
class DesktopSettingsView extends StatefulWidget {
  const DesktopSettingsView({super.key, required this.nav});

  final DesktopNavController nav;

  @override
  State<DesktopSettingsView> createState() => _DesktopSettingsViewState();
}

class _DesktopSettingsViewState extends State<DesktopSettingsView> {
  final ScrollController _scrollCtrl = ScrollController();
  final GlobalKey _updateSectionKey = GlobalKey();
  int _tab = 0;
  int _lastUpdateFocusSeq = 0;
  bool _highlightUpdateCard = false;
  Timer? _highlightTimer;
  Timer? _focusRetryTimer;

  // Appearance / backdrop picks
  List<Track> _coverCandidates = const [];
  String? _pinnedArtUrl;
  bool _loadingCovers = false;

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
    _scrollCtrl.dispose();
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
    if (fromInit) {
      _tab = 4;
      _highlightUpdateCard = true;
    } else if (mounted) {
      setState(() {
        _tab = 4;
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

  void _onHistoryChanged() {
    if (!_inWidgetTest) {
      unawaited(_refreshListenCount());
    }
  }

  Future<void> _refreshListenCount() async {
    try {
      final hist = await listenHistory();
      if (mounted) setState(() => _listenCount = hist.length);
    } catch (_) {}
  }

  Future<void> _loadInitial() async {
    if (_inWidgetTest) {
      return;
    }
    unawaited(_loadCoverCandidates());
    unawaited(_loadPlaybackState());
    unawaited(_loadStorageState());
    unawaited(_loadAppVersion());
    unawaited(_safeRefreshWave());
  }

  Future<void> _safeRefreshWave() async {
    try {
      await refreshWaveState();
    } catch (_) {}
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
      if (!mounted) return;
      setState(() {
        if (kbps != null && kbps.isNotEmpty) _streamKbps = kbps;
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
      final lh = await listenHistory();
      if (!mounted) return;
      setState(() {
        _cacheCount = cCount;
        _cacheMb = cMb;
        _downloadsCount = dCount;
        _downloadsMb = dMb;
        _cacheLimitMb = int.tryParse(limStr ?? '') ?? 2048;
        _searchCount = sh.length;
        _listenCount = lh.length;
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

  Future<void> _saveAccent(String id) async {
    themeAccent.value = id;
    try {
      await setSetting(key: 'ui_accent', value: id);
    } catch (_) {}
    if (!_inWidgetTest) {
      unawaited(syncAccentToProfileTheme(id));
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
      builder: (ctx) => _DesktopKeybindsDialog(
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
    await showDialog<void>(
      context: context,
      builder: (_) => const _DesktopWaveBansDialog(),
    );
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
      await setSetting(key: 'flutter_downloads_v1', value: '');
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
      unawaited(a.rebuildWaveQueue(smartWave));
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final tabs = [
      (label: tr('Интерфейс'), icon: Icons.palette_outlined),
      (label: tr('Моя волна'), icon: Icons.waves_rounded),
      (label: tr('Воспроизведение'), icon: Icons.graphic_eq_rounded),
      (label: tr('Приватность'), icon: Icons.shield_outlined),
      (label: tr('Память и данные'), icon: Icons.storage_rounded),
    ];

    return SingleChildScrollView(
      controller: _scrollCtrl,
      padding: const EdgeInsets.fromLTRB(28, 24, 28, 40),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 760),
          child: ValueListenableBuilder<String>(
            valueListenable: appLang,
            builder: (_, _, _) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  tr('Настройки'),
                  style: const TextStyle(
                    fontSize: 26,
                    fontWeight: FontWeight.w800,
                    letterSpacing: -0.5,
                    color: Color(0xFFF5F6F8),
                  ),
                ),
                const SizedBox(height: 16),
                DesktopSegGlider(
                  selectedIndex: _tab,
                  count: tabs.length,
                  height: 44,
                  padding: 4,
                  pillColor: cs.primary.withValues(alpha: 0.2),
                  backgroundColor: Colors.white.withValues(alpha: 0.04),
                  child: Row(
                    children: [
                      for (var i = 0; i < tabs.length; i++)
                        Expanded(
                          child: InkWell(
                            borderRadius: BorderRadius.circular(10),
                            onTap: () {
                              if (_tab == i) return;
                              widget.nav.settingsTab = i;
                              setState(() => _tab = i);
                              if (i == 4 && !_inWidgetTest) {
                                unawaited(_loadStorageState());
                              }
                            },
                            child: Center(
                              child: Padding(
                                padding:
                                    const EdgeInsets.symmetric(horizontal: 6),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      tabs[i].icon,
                                      size: 16,
                                      color: _tab == i
                                          ? cs.primary
                                          : Colors.white.withValues(alpha: 0.65),
                                    ),
                                    const SizedBox(width: 6),
                                    Flexible(
                                      child: Text(
                                        tabs[i].label,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: _tab == i
                                              ? FontWeight.w700
                                              : FontWeight.w500,
                                          color: _tab == i
                                              ? const Color(0xFFF5F6F8)
                                              : Colors.white
                                                  .withValues(alpha: 0.65),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 20),
                DesktopHorizontalTabTransition(
                  tabIndex: _tab,
                  slidePx: 24.0,
                  child: KeyedSubtree(
                    key: ValueKey<int>(_tab),
                    child: switch (_tab) {
                      0 => _buildInterfaceTab(cs),
                      1 => _buildWaveTab(cs),
                      2 => _buildPlaybackTab(cs),
                      3 => _buildPrivacyTab(cs),
                      _ => _buildStorageTab(cs),
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildInterfaceTab(ColorScheme cs) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DesktopCascadeItem(
          index: 0,
          child: _SettingsSection(
            title: tr('Палитра и фон'),
            children: [
              ValueListenableBuilder<String>(
                valueListenable: themeAccent,
                builder: (_, currentAccent, _) {
                  final activeName = _accentNames[currentAccent] != null
                      ? tr(_accentNames[currentAccent]!)
                      : currentAccent;
                  return _SettingsRow(
                    icon: Icons.color_lens_rounded,
                    iconColor: cs.primary,
                    title: tr('Акцентный цвет'),
                    subtitle: activeName,
                    below: Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: Wrap(
                        spacing: 10,
                        runSpacing: 10,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          for (final entry in accents.entries)
                            _ColorDot(
                              color: entry.value,
                              selected: currentAccent == entry.key,
                              tooltip: tr(
                                _accentNames[entry.key] ?? entry.key,
                              ),
                              onTap: () => _saveAccent(entry.key),
                            ),
                          Container(
                            width: 1,
                            height: 20,
                            color: cs.outlineVariant.withValues(alpha: 0.45),
                          ),
                          _PipetteDotButton(
                            onTap: () async {
                              final picked = await openScreenOrImagePipette(
                                context,
                                initial: resolveAccentColor(currentAccent),
                              );
                              if (picked != null && mounted) {
                                await _saveAccent(colorToHex(picked));
                              }
                            },
                          ),
                          _CustomDotButton(
                            selected: isHexColorString(currentAccent),
                            customColor: isHexColorString(currentAccent)
                                ? parseHexColor(currentAccent)
                                : null,
                            tooltip: tr('Свой цвет'),
                            onTap: _openCustomAccentDialog,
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
                  return _SettingsRow(
                    icon: Icons.gradient_rounded,
                    iconColor: cs.tertiary,
                    title: tr('Фон приложения и профиля'),
                    subtitle: appLang.value == 'en'
                        ? 'Uniform matte theme by default, or optional soft backdrop'
                        : 'Единая матовая тема по умолчанию или мягкая подсветка фона',
                    below: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const SizedBox(height: 12),
                        _SegmentedPills<String>(
                          value: grad.mode,
                          options: [
                            (value: 'off', label: tr('Выкл'), icon: null),
                            (value: 'color', label: tr('Цвет'), icon: null),
                            (value: 'pinned', label: tr('Витрина'), icon: null),
                            (
                              value: 'track',
                              label: appLang.value == 'en'
                                  ? 'From track'
                                  : 'От трека',
                              icon: null,
                            ),
                          ],
                          onChanged: _setGradientMode,
                        ),
                        if (grad.mode == 'pinned') ...[
                          const SizedBox(height: 12),
                          _ShowcaseArtStrip(
                            tracks: _coverCandidates,
                            selectedArt: grad.art ?? _pinnedArtUrl,
                            onSelect: (url) async {
                              await saveAppGradient(
                                grad.copyWith(mode: 'pinned', art: url),
                              );
                              tick();
                            },
                          ),
                        ],
                        if (grad.mode == 'color') ...[
                          const SizedBox(height: 12),
                          Wrap(
                            spacing: 10,
                            runSpacing: 10,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              for (final c in gradientColors)
                                _ColorDot(
                                  color: c,
                                  selected: grad.color?.toARGB32() ==
                                      c.toARGB32(),
                                  onTap: () async {
                                    await saveAppGradient(
                                      grad.copyWith(mode: 'color', color: c),
                                    );
                                    tick();
                                  },
                                ),
                              Container(
                                width: 1,
                                height: 20,
                                color: cs.outlineVariant.withValues(alpha: 0.45),
                              ),
                              _PipetteDotButton(
                                onTap: () async {
                                  final picked = await openScreenOrImagePipette(
                                    context,
                                    initial: activeBgColor,
                                  );
                                  if (picked != null && mounted) {
                                    await saveAppGradient(
                                      grad.copyWith(mode: 'color', color: picked),
                                    );
                                    tick();
                                  }
                                },
                              ),
                              _CustomDotButton(
                                selected: grad.color != null &&
                                    !gradientColors.any(
                                      (c) =>
                                          c.toARGB32() ==
                                          activeBgColor.toARGB32(),
                                    ),
                                customColor: grad.color,
                                tooltip: tr('Свой цвет'),
                                onTap: _openCustomBgColorDialog,
                              ),
                            ],
                          ),
                        ],
                        const SizedBox(height: 12),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 8,
                          ),
                          decoration: BoxDecoration(
                            color: DesktopTokens.cardSurface(context),
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(
                              color: grad.vivid && grad.mode != 'off'
                                  ? cs.primary.withValues(alpha: 0.42)
                                  : cs.outlineVariant.withValues(alpha: 0.28),
                            ),
                          ),
                          child: Row(
                            children: [
                              Container(
                                width: 32,
                                height: 32,
                                decoration: BoxDecoration(
                                  color: (grad.vivid && grad.mode != 'off'
                                          ? cs.primary
                                          : cs.onSurfaceVariant)
                                      .withValues(alpha: 0.14),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Icon(
                                  Icons.auto_awesome_rounded,
                                  size: 18,
                                  color: grad.vivid && grad.mode != 'off'
                                      ? cs.primary
                                      : cs.onSurfaceVariant,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      appLang.value == 'en'
                                          ? 'Vivid gradient (browser style)'
                                          : 'Яркий градиент (как в браузере)',
                                      style: TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w700,
                                        color: cs.onSurface,
                                      ),
                                    ),
                                    const SizedBox(height: 1),
                                    Text(
                                      appLang.value == 'en'
                                          ? 'Richer multi-layer glow and clearer frosted glass panels'
                                          : 'Насыщенное свечение фона и более прозрачное стекло панелей',
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: cs.onSurfaceVariant,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              const SizedBox(width: 8),
                              Switch(
                                value: grad.vivid && grad.mode != 'off',
                                onChanged: (next) async {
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
                                },
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 14),
                        _ShellMiniPreview(
                          gradient: grad,
                          accent: cs.primary,
                        ),
                      ],
                    ),
                  );
                },
              ),
            ],
          ),
        ),
        const SizedBox(height: 20),
        DesktopCascadeItem(
          index: 1,
          child: _SettingsSection(
            title: tr('Профиль'),
            children: const [
              ProfileThemeSourcePanel(desktop: true),
            ],
          ),
        ),
        const SizedBox(height: 20),
        DesktopCascadeItem(
          index: 2,
          child: _SettingsSection(
            title: tr('Окно и управление'),
            children: [
              ValueListenableBuilder<AnimationQuality>(
                valueListenable: animQuality,
                builder: (context, q, _) {
                  final sub = switch (q) {
                    AnimationQuality.smooth =>
                      tr('Плавные переходы и отклик (по умолчанию)'),
                    AnimationQuality.reduced =>
                      tr('Облегчённые переходы — меньше нагрузка на ПК'),
                    AnimationQuality.off =>
                      tr('Анимации отключены — максимум производительности'),
                  };
                  return _SettingsRow(
                    icon: Icons.motion_photos_on_rounded,
                    iconColor: cs.primary,
                    title: tr('Анимации и плавность'),
                    subtitle: sub,
                    trailing: _SegmentedPills<AnimationQuality>(
                      value: q,
                      options: [
                        (
                          value: AnimationQuality.smooth,
                          label: tr('Плавно'),
                          icon: null,
                        ),
                        (
                          value: AnimationQuality.reduced,
                          label: tr('Экономно'),
                          icon: null,
                        ),
                        (
                          value: AnimationQuality.off,
                          label: tr('Выкл'),
                          icon: null,
                        ),
                      ],
                      onChanged: (v) {
                        tick();
                        unawaited(setAnimQuality(v));
                      },
                    ),
                  );
                },
              ),
              ValueListenableBuilder<AnimPausePolicy>(
                valueListenable: animPausePolicy,
                builder: (context, policy, _) {
                  final sub = switch (policy) {
                    AnimPausePolicy.unfocused => tr(
                      'Пауза волн и свечения, когда окно не в фокусе или свёрнуто',
                    ),
                    AnimPausePolicy.minimized => tr(
                      'Пауза только при сворачивании окна или в трее',
                    ),
                    AnimPausePolicy.never => tr(
                      'Волны и анимации не ставятся на паузу в фоне',
                    ),
                  };
                  return _SettingsRow(
                    icon: Icons.energy_savings_leaf_rounded,
                    iconColor: cs.primary,
                    title: tr('Пауза анимаций в фоне'),
                    subtitle: sub,
                    trailing: _SegmentedPills<AnimPausePolicy>(
                      value: policy,
                      options: [
                        (
                          value: AnimPausePolicy.unfocused,
                          label: tr('Неактивно'),
                          icon: null,
                        ),
                        (
                          value: AnimPausePolicy.minimized,
                          label: tr('Свёрнуто'),
                          icon: null,
                        ),
                        (
                          value: AnimPausePolicy.never,
                          label: tr('Всегда'),
                          icon: null,
                        ),
                      ],
                      onChanged: (v) {
                        tick();
                        unawaited(setAnimPausePolicy(v));
                      },
                    ),
                  );
                },
              ),
              ValueListenableBuilder<ProgressBarCompanion>(
                valueListenable: progressBarCompanion,
                builder: (context, companion, _) {
                  final sub = switch (companion) {
                    ProgressBarCompanion.none => tr(
                      'Адаптивный ползунок в цвет темы и мягкая фоновая заливка',
                    ),
                    ProgressBarCompanion.car => tr(
                      'Машинка с красным следом, фарами, выхлопом и задним ходом',
                    ),
                    ProgressBarCompanion.duck => tr(
                      'Уточка подпрыгивает и пульсирует под бас трека',
                    ),
                    ProgressBarCompanion.nyan => tr(
                      'Nyan-кот с 6-полосной волнистой пиксельной радугой',
                    ),
                    ProgressBarCompanion.cosmic => tr(
                      'Космический градиент #9B84EC → #52B6FF и звёздная пыль',
                    ),
                  };
                  final styles = [
                    (
                      value: ProgressBarCompanion.none,
                      label: tr('Стандарт'),
                      icon: Icons.linear_scale_rounded,
                      accent: cs.primary,
                    ),
                    (
                      value: ProgressBarCompanion.car,
                      label: tr('Машинка'),
                      icon: Icons.directions_car_rounded,
                      accent: const Color(0xFFE82238),
                    ),
                    (
                      value: ProgressBarCompanion.duck,
                      label: tr('Уточка'),
                      icon: Icons.cruelty_free_rounded,
                      accent: const Color(0xFFFFD43B),
                    ),
                    (
                      value: ProgressBarCompanion.nyan,
                      label: 'Nyan',
                      icon: Icons.auto_awesome_rounded,
                      accent: const Color(0xFFFF66B2),
                    ),
                    (
                      value: ProgressBarCompanion.cosmic,
                      label: tr('Космос'),
                      icon: Icons.rocket_launch_rounded,
                      accent: const Color(0xFF7C9BFF),
                    ),
                  ];
                  return _SettingsRow(
                    icon: Icons.auto_awesome_motion_rounded,
                    iconColor: cs.primary,
                    title: tr('Стиль прогресс-бара'),
                    subtitle: sub,
                    below: Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final s in styles)
                            _WaveChoiceCard(
                              label: s.label,
                              icon: s.icon,
                              accent: s.accent,
                              selected: companion == s.value,
                              onTap: () {
                                tick();
                                unawaited(setProgressBarCompanion(s.value));
                              },
                            ),
                        ],
                      ),
                    ),
                  );
                },
              ),
              ValueListenableBuilder<double>(
                valueListenable: desktopUiZoom,
                builder: (_, zoom, _) => _SettingsRow(
                  icon: Icons.zoom_in_rounded,
                  iconColor: cs.primary,
                  title: tr('Масштаб интерфейса'),
                  subtitle: tr('Размер текста и элементов управления'),
                  trailing: _SegmentedPills<double>(
                    value: _snapZoom(zoom),
                    options: const [
                      (value: 0.9, label: '90%', icon: null),
                      (value: 1.0, label: '100%', icon: null),
                      (value: 1.1, label: '110%', icon: null),
                      (value: 1.25, label: '125%', icon: null),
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
                    iconColor: cs.primary,
                    leadingWidget: Container(
                      width: 38,
                      height: 38,
                      decoration: BoxDecoration(
                        color: cs.primary.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(11),
                      ),
                      child: Center(
                        child: SidebarToggleIcon(
                          isLeft: false,
                          isOpen: enabled,
                          color: cs.primary,
                          size: 18,
                        ),
                      ),
                    ),
                    title: tr('Боковая панель'),
                    subtitle: tr('Очередь, текст и похожие треки справа'),
                    trailing: _DesktopSwitch(
                      value: enabled,
                      onChanged: widget.nav.setRightSideEnabled,
                    ),
                  );
                },
              ),
              _SettingsRow(
                icon: Icons.translate_rounded,
                iconColor: cs.primary,
                title: tr('Язык / Language'),
                subtitle: appLang.value == 'en'
                    ? 'Interface language'
                    : 'Язык интерфейса приложения',
                trailing: _SegmentedPills<String>(
                  value: appLang.value,
                  options: const [
                    (value: 'ru', label: 'Русский', icon: null),
                    (value: 'en', label: 'English', icon: null),
                  ],
                  onChanged: (code) async {
                    await setLang(code);
                    if (mounted) setState(() {});
                  },
                ),
              ),
              _SettingsRow(
                icon: Icons.keyboard_rounded,
                iconColor: cs.primary,
                title: tr('Горячие клавиши'),
                subtitle: 'Space, ← / →, ↑ / ↓, M, Ctrl+K, Esc',
                trailing: Icon(
                  Icons.chevron_right_rounded,
                  color: cs.onSurfaceVariant,
                ),
                onTap: _openKeybindsDialog,
              ),
            ],
          ),
        ),
      ],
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
      ]),
      builder: (_, _) {
        final warm = waveWarm.value || waveListenedCount.value >= 30;
        final moods = [
          (
            id: 0,
            label: tr('Любое'),
            icon: Icons.auto_awesome_rounded,
            color: cs.primary,
          ),
          (
            id: 1,
            label: tr('Грустное'),
            icon: Icons.water_drop_rounded,
            color: const Color(0xFF5FA8FF),
          ),
          (
            id: 2,
            label: tr('Бодрое'),
            icon: Icons.bolt_rounded,
            color: const Color(0xFFFF7A45),
          ),
          (
            id: 3,
            label: tr('Спокойное'),
            icon: Icons.spa_rounded,
            color: const Color(0xFF4CC38A),
          ),
          (
            id: 4,
            label: tr('Мрачное'),
            icon: Icons.dark_mode_rounded,
            color: const Color(0xFF9C7CF8),
          ),
        ];
        final chars = [
          (
            id: 0,
            label: tr('Всё'),
            icon: Icons.all_inclusive_rounded,
          ),
          (
            id: 1,
            label: tr('Любимое'),
            icon: Icons.favorite_rounded,
          ),
          (
            id: 2,
            label: tr('Незнакомое'),
            icon: Icons.explore_rounded,
          ),
          (
            id: 3,
            label: tr('Популярное'),
            icon: Icons.trending_up_rounded,
          ),
        ];

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DesktopCascadeItem(
              index: 0,
              child: Container(
                padding: const EdgeInsets.all(18),
                decoration: DesktopTokens.panelDecoration(
                  context,
                  color: DesktopTokens.cardSurface(context),
                  radius: DesktopTokens.cardRadius,
                ),
                child: Row(
                  children: [
                    Container(
                      width: 46,
                      height: 46,
                      decoration: BoxDecoration(
                        color: cs.primaryContainer,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Icon(
                        Icons.waves_rounded,
                        color: cs.onPrimaryContainer,
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            tr('Персональный поток'),
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              color: cs.onSurface,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            warm
                                ? tr(
                                    'Подбор настроен под ваш вкус и историю прослушиваний',
                                  )
                                : '${waveListenedCount.value} / 30 ${tr('прослушиваний до разблокировки характеров')}',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: Colors.white.withValues(alpha: 0.65),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    FilledButton.tonalIcon(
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
                      icon: const Icon(Icons.play_arrow_rounded, size: 18),
                      label: Text(tr('Включить')),
                    ),
                    const SizedBox(width: 8),
                    TextButton(
                      onPressed: () async {
                        await setWaveMood(0);
                        await setWaveCharacter(0);
                        await setWaveDurationFilter(true);
                        _rebuildWaveIfPlaying();
                        tick();
                      },
                      child: Text(tr('Сбросить')),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 18),
            DesktopCascadeItem(
              index: 1,
              child: _SettingsSection(
                title: tr('Настроение и характер'),
                children: [
                  _SettingsRow(
                    icon: Icons.mood_rounded,
                    iconColor: cs.primary,
                    title: tr('Настроение волны'),
                    below: Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final m in moods)
                            _WaveChoiceCard(
                              label: m.label,
                              icon: m.icon,
                              accent: m.color,
                              selected: waveMood.value == m.id,
                              onTap: () async {
                                tick();
                                await setWaveMood(m.id);
                                _rebuildWaveIfPlaying();
                              },
                            ),
                        ],
                      ),
                    ),
                  ),
                  _SettingsRow(
                    icon: Icons.explore_rounded,
                    iconColor: cs.primary,
                    title: tr('Характер потока'),
                    subtitle: warm
                        ? tr('Как часто предлагать незнакомые треки')
                        : tr('Откроется после 30 прослушиваний в волне'),
                    below: Padding(
                      padding: const EdgeInsets.only(top: 10),
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final c in chars)
                            _WaveChoiceCard(
                              label: c.label,
                              icon: !warm && c.id != 0
                                  ? Icons.lock_outline_rounded
                                  : c.icon,
                              accent: cs.primary,
                              locked: !warm && c.id != 0,
                              selected: waveCharacter.value == c.id,
                              onTap: () async {
                                if (!warm && c.id != 0) {
                                  _snack(
                                    tr(
                                      'Послушайте ещё немного треков, чтобы открыть все режимы',
                                    ),
                                  );
                                  return;
                                }
                                tick();
                                await setWaveCharacter(c.id);
                                _rebuildWaveIfPlaying();
                              },
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 18),
            DesktopCascadeItem(
              index: 2,
              child: _SettingsSection(
                title: tr('Фильтры и интерфейс волны'),
                children: [
                  _SettingsRow(
                    icon: Icons.local_fire_department_rounded,
                    iconColor: const Color(0xFFFF7A45),
                    leadingWidget: Container(
                      width: 38,
                      height: 38,
                      decoration: BoxDecoration(
                        color: const Color(0xFFFF7A45).withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(11),
                      ),
                      child: Center(
                        child: StreakFireIcon(
                          size: 20,
                          color: waveShowStreak.value
                              ? const Color(0xFFFF7A45)
                              : Colors.white38,
                        ),
                      ),
                    ),
                    title: tr('Огонёк треков подряд'),
                    subtitle: waveStreak.value.streak > 0
                        ? '${tr('Текущая серия')}: ${waveStreak.value.streak}'
                        : tr('Показывать серию прослушиваний без пропусков'),
                    trailing: _DesktopSwitch(
                      value: waveShowStreak.value,
                      onChanged: (v) => setWaveShowStreak(v),
                    ),
                  ),
                  _SettingsRow(
                    icon: Icons.schedule_rounded,
                    iconColor: cs.primary,
                    title: tr('Фильтр длительности'),
                    subtitle: tr(
                      'Отсеивать слишком короткие и очень длинные треки',
                    ),
                    trailing: _DesktopSwitch(
                      value: waveDurationFilter.value,
                      onChanged: (v) async {
                        await setWaveDurationFilter(v);
                        _rebuildWaveIfPlaying();
                      },
                    ),
                  ),
                  _SettingsRow(
                    icon: Icons.block_rounded,
                    iconColor: DesktopTokens.err,
                    title: tr('Скрытые исполнители'),
                    subtitle: waveBans.value.isEmpty
                        ? tr('Никто не скрыт')
                        : '${waveBans.value.length} ${tr('скрыто из волны')}',
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (waveBans.value.isNotEmpty)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: Colors.white.withValues(alpha: 0.08),
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              '${waveBans.value.length}',
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        const SizedBox(width: 6),
                        Icon(
                          Icons.chevron_right_rounded,
                          color: cs.onSurfaceVariant,
                        ),
                      ],
                    ),
                    onTap: _openWaveBansDialog,
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildPlaybackTab(ColorScheme cs) {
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

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DesktopCascadeItem(
          index: 0,
          child: _SettingsSection(
            title: tr('Качество и звучание'),
            children: [
              _SettingsRow(
                icon: Icons.high_quality_rounded,
                iconColor: cs.primary,
                title: tr('Качество потока'),
                subtitle: tr('Автоматически подбирает оптимальный битрейт'),
                trailing: _SegmentedPills<String>(
                  value: _streamKbps,
                  options: [
                    (value: '0', label: tr('Авто'), icon: null),
                    (value: '128', label: tr('Высокое'), icon: null),
                    (value: '64', label: tr('Экономия'), icon: null),
                  ],
                  onChanged: (v) async {
                    setState(() => _streamKbps = v);
                    try {
                      await setSetting(key: 'stream_kbps', value: v);
                      await setStreamQuality(maxKbps: int.tryParse(v) ?? 0);
                    } catch (_) {}
                    tick();
                  },
                ),
              ),
              _SettingsRow(
                icon: Icons.blur_on_rounded,
                iconColor: cs.primary,
                title: tr('Плавные переходы'),
                subtitle: tr('Кроссфейд при переключении треков'),
                trailing: _SegmentedPills<int>(
                  value: _fadeSec,
                  options: [
                    (value: 0, label: tr('Выкл'), icon: null),
                    (value: 3, label: '3 ${tr('с')}', icon: null),
                    (value: 6, label: '6 ${tr('с')}', icon: null),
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
                iconColor: cs.primary,
                title: tr('Выравнивание громкости'),
                subtitle: tr('Одинаковый уровень громкости между треками'),
                trailing: _DesktopSwitch(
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
          ),
        ),
        const SizedBox(height: 18),
        DesktopCascadeItem(
          index: 1,
          child: _SettingsSection(
            title: tr('Инструменты и вывод'),
            children: [
              _SettingsRow(
                icon: Icons.tune_rounded,
                iconColor: cs.primary,
                title: tr('Эквалайзер'),
                subtitle: tr('Пресеты и 10-полосная настройка частот'),
                trailing: Icon(
                  Icons.chevron_right_rounded,
                  color: cs.onSurfaceVariant,
                ),
                onTap: () => showDesktopEqualizerDialog(context),
              ),
              _SettingsRow(
                icon: Icons.bedtime_rounded,
                iconColor: cs.primary,
                title: tr('Таймер сна'),
                subtitle: sleepSubtitle(),
                trailing: Icon(
                  Icons.chevron_right_rounded,
                  color: cs.onSurfaceVariant,
                ),
                onTap: () async {
                  await showDesktopSleepDialog(context);
                  if (mounted) setState(() {});
                },
              ),
              if (_isDesktopNative)
                _SettingsRow(
                  icon: Icons.speaker_rounded,
                  iconColor: cs.primary,
                  title: _outputDeviceLabel,
                  subtitle: _selectedWasapiDevice ?? tr('Системное по умолчанию'),
                  trailing: Icon(
                    Icons.chevron_right_rounded,
                    color: cs.onSurfaceVariant,
                  ),
                  onTap: _openWasapiDialog,
                ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildPrivacyTab(ColorScheme cs) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DesktopCascadeItem(
          index: 0,
          child: _SettingsSection(
            title: tr('Приватность и профиль'),
            children: [
              ValueListenableBuilder<bool>(
                valueListenable: incognitoOn,
                builder: (_, inc, _) => _SettingsRow(
                  icon: Icons.visibility_off_rounded,
                  iconColor: cs.primary,
                  title: tr('Режим инкогнито'),
                  subtitle: tr(
                    'Не сохранять историю прослушиваний и не обновлять вкус',
                  ),
                  trailing: _DesktopSwitch(
                    value: inc,
                    onChanged: (v) async {
                      incognitoOn.value = v;
                      try {
                        await setSetting(key: 'incognito', value: v ? '1' : '0');
                      } catch (_) {}
                      tick();
                    },
                  ),
                ),
              ),
              _SettingsRow(
                icon: Icons.lock_person_rounded,
                iconColor: cs.primary,
                title: tr('Настройки приватности'),
                subtitle: tr(
                  'Кто видит профиль, статистику, плейлисты и приглашения',
                ),
                trailing: Icon(
                  Icons.chevron_right_rounded,
                  color: cs.onSurfaceVariant,
                ),
                onTap: _openPrivacyDialog,
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        DesktopCascadeItem(
          index: 1,
          child: _SettingsSection(
            title: tr('Сообщество и помощь'),
            children: [
              _SettingsRow(
                icon: Icons.group_rounded,
                iconColor: cs.primary,
                title: tr('Друзья и заявки'),
                subtitle: tr('Поиск пользователей, друзья и заявки в друзья'),
                trailing: Icon(
                  Icons.chevron_right_rounded,
                  color: cs.onSurfaceVariant,
                ),
                onTap: _openFriendsDialog,
              ),
              _SettingsRow(
                icon: Icons.feedback_outlined,
                iconColor: cs.primary,
                title: tr('Обратная связь'),
                subtitle: tr(
                  'Сообщить об ошибке, предложить улучшение или написать в поддержку',
                ),
                trailing: Icon(
                  Icons.chevron_right_rounded,
                  color: cs.onSurfaceVariant,
                ),
                onTap: () => showDesktopFeedbackDialog(context),
              ),
            ],
          ),
        ),
        const DesktopCascadeItem(
          index: 2,
          child: FeedbackSettingsCard(),
        ),
      ],
    );
  }

  Widget _buildStorageTab(ColorScheme cs) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DesktopCascadeItem(
          index: 0,
          child: _SettingsSection(
            title: tr('Кэш и загрузки'),
            children: [
              ValueListenableBuilder<bool>(
                valueListenable: cacheOn,
                builder: (_, enabled, _) => _SettingsRow(
                  icon: Icons.cached_rounded,
                  iconColor: cs.primary,
                  title: tr('Кэшировать прослушиваемые треки'),
                  subtitle: tr('Ускоряет повторное воспроизведение'),
                  trailing: _DesktopSwitch(
                    value: enabled,
                    onChanged: (v) async {
                      cacheOn.value = v;
                      try {
                        await setSetting(
                          key: 'cache_enabled',
                          value: v ? '1' : '0',
                        );
                        await setCacheEnabled(on_: v);
                      } catch (_) {}
                    },
                  ),
                ),
              ),
              _SettingsRow(
                icon: Icons.data_usage_rounded,
                iconColor: cs.primary,
                title: tr('Лимит кэша'),
                subtitle: tr('Максимальный объём временных аудиофайлов'),
                trailing: _SegmentedPills<int>(
                  value: _cacheLimitMb,
                  options: const [
                    (value: 256, label: '256 MB', icon: null),
                    (value: 512, label: '512 MB', icon: null),
                    (value: 1024, label: '1 GB', icon: null),
                    (value: 2048, label: '2 GB', icon: null),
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
              _SettingsRow(
                icon: Icons.cleaning_services_rounded,
                iconColor: cs.primary,
                title: tr('Кэш аудио'),
                subtitle: _loadingStorage
                    ? tr('Подсчёт...')
                    : _formatCacheStat(_cacheCount, _cacheMb),
                trailing: FilledButton.tonal(
                  onPressed: _clearCacheConfirmed,
                  child: Text(tr('Очистить')),
                ),
              ),
              _SettingsRow(
                icon: Icons.download_done_rounded,
                iconColor: cs.primary,
                title: tr('Скачанные треки'),
                subtitle: _loadingStorage
                    ? tr('Подсчёт...')
                    : _formatCacheStat(_downloadsCount, _downloadsMb),
                trailing: FilledButton.tonal(
                  onPressed: _clearDownloadsConfirmed,
                  child: Text(tr('Удалить всё')),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        DesktopCascadeItem(
          index: 1,
          child: _SettingsSection(
            title: tr('История и импорт'),
            children: [
              ValueListenableBuilder<int>(
                valueListenable: historyVersion,
                builder: (_, _, _) => _SettingsRow(
                  icon: Icons.history_rounded,
                  iconColor: cs.primary,
                  title: tr('История прослушиваний'),
                  subtitle:
                      '$_listenCount ${plural(_listenCount, 'трек', 'трека', 'треков', 'track', 'tracks')}',
                  trailing: FilledButton.tonal(
                    onPressed: _clearListenHistoryConfirmed,
                    child: Text(tr('Очистить')),
                  ),
                ),
              ),
              _SettingsRow(
                icon: Icons.manage_search_rounded,
                iconColor: cs.primary,
                title: tr('История поиска'),
                subtitle:
                    '$_searchCount ${plural(_searchCount, 'запрос', 'запроса', 'запросов', 'query', 'queries')}',
                trailing: FilledButton.tonal(
                  onPressed: _clearSearchHistoryConfirmed,
                  child: Text(tr('Очистить')),
                ),
              ),
              _SettingsRow(
                icon: Icons.library_add_rounded,
                iconColor: cs.primary,
                title: tr('Импорт медиатеки'),
                subtitle: tr('Перенести лайки и плейлисты из других сервисов'),
                trailing: Icon(
                  Icons.chevron_right_rounded,
                  color: cs.onSurfaceVariant,
                ),
                onTap: () => openImport(context),
              ),
            ],
          ),
        ),
        const SizedBox(height: 18),
        DesktopCascadeItem(
          index: 2,
          child: ListenableBuilder(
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
                trailing = TextButton(
                  onPressed: updater.cancel,
                  child: Text(tr('Отмена')),
                );
              } else if (showBusySpinner) {
                trailing = const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                );
              } else if (updater.isReadyToRestart) {
                trailing = FilledButton(
                  onPressed: () => unawaited(updater.relaunchUpdatedApp()),
                  child: Text(tr('Перезапустить')),
                );
              } else if (rel != null) {
                trailing = Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    FilledButton(
                      onPressed: () => unawaited(
                        updater.downloadAndApply(rel, background: false),
                      ),
                      child: Text(
                        updater.isReadyToInstall
                            ? tr('Установить')
                            : tr('Обновить'),
                      ),
                    ),
                  ],
                );
              } else {
                trailing = FilledButton.tonal(
                  onPressed: _checkUpdates,
                  child: Text(tr('Проверить обновления')),
                );
              }

              return KeyedSubtree(
                key: _updateSectionKey,
                child: _SettingsSection(
                  title: tr('О приложении'),
                  highlight: _highlightUpdateCard,
                  children: [
                  _SettingsRow(
                    icon: Icons.music_note_rounded,
                    iconColor: cs.primary,
                    title: _versionLabel,
                    subtitle: sub,
                    trailing: trailing,
                  ),
                  if (updater.progress != null ||
                      (rel != null && rel.notes.isNotEmpty))
                    Padding(
                      padding: const EdgeInsets.fromLTRB(56, 0, 16, 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (rel != null && rel.notes.isNotEmpty) ...[
                            Text(
                              rel.notes,
                              style: TextStyle(
                                fontSize: 12.5,
                                color: cs.onSurfaceVariant,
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
                                minHeight: 6,
                              ),
                            ),
                        ],
                      ),
                    ),
                  _SettingsRow(
                    icon: Icons.autorenew_rounded,
                    iconColor: cs.primary,
                    title: tr('Автообновление в фоне'),
                    subtitle: tr(
                      'Скачивает и подготавливает обновления автоматически в фоне',
                    ),
                    trailing: _DesktopSwitch(
                      value: autoUpdateOn.value,
                      onChanged: (v) => unawaited(setAutoUpdateEnabled(v)),
                    ),
                  ),
                ],
                ),
              );
            },
          ),
        ),
        const DesktopCascadeItem(
          index: 3,
          child: FeedbackSettingsCard(),
        ),
      ],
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
    final cs = Theme.of(context).colorScheme;
    final baseDecoration = DesktopTokens.panelDecoration(context);
    final decoration = highlight
        ? baseDecoration.copyWith(
            border: Border.all(
              color: cs.primary.withValues(alpha: 0.85),
              width: 1.6,
            ),
            boxShadow: [
              BoxShadow(
                color: cs.primary.withValues(alpha: 0.24),
                blurRadius: 18,
              ),
            ],
          )
        : baseDecoration;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 8),
          child: Text(
            title.toUpperCase(),
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w700,
              letterSpacing: 0.8,
              color: Colors.white.withValues(alpha: 0.48),
            ),
          ),
        ),
        AnimatedContainer(
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOutCubic,
          decoration: decoration,
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = 0; i < children.length; i++) ...[
                if (i > 0)
                  Divider(
                    height: 1,
                    thickness: 1,
                    color: Colors.white.withValues(alpha: 0.06),
                  ),
                children[i],
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _SettingsRow extends StatelessWidget {
  const _SettingsRow({
    required this.icon,
    required this.iconColor,
    required this.title,
    this.subtitle,
    this.trailing,
    this.onTap,
    this.below,
    this.leadingWidget,
  });

  final IconData icon;
  final Color iconColor;
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;
  final Widget? below;
  final Widget? leadingWidget;

  @override
  Widget build(BuildContext context) {
    final content = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              leadingWidget ??
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: iconColor.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: Icon(icon, size: 19, color: iconColor),
                  ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFFF5F6F8),
                      ),
                    ),
                    if (subtitle != null && subtitle!.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        subtitle!,
                        style: TextStyle(
                          fontSize: 12.5,
                          color: Colors.white.withValues(alpha: 0.56),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              if (trailing != null) ...[
                const SizedBox(width: 12),
                trailing!,
              ],
            ],
          ),
          ?below,
        ],
      ),
    );

    if (onTap == null) return content;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        hoverColor: Colors.white.withValues(alpha: 0.03),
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
        color: Colors.white.withValues(alpha: 0.05),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: Colors.white.withValues(alpha: 0.07)),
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
                        ? cs.primary.withValues(alpha: 0.22)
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
                              : Colors.white.withValues(alpha: 0.6),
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
                              ? const Color(0xFFF5F6F8)
                              : Colors.white.withValues(alpha: 0.65),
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

class _DesktopSwitch extends StatelessWidget {
  const _DesktopSwitch({required this.value, required this.onChanged});

  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return GestureDetector(
      onTap: () => onChanged(!value),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          width: 46,
          height: 26,
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(
            color: value ? cs.primary : Colors.white.withValues(alpha: 0.14),
            borderRadius: BorderRadius.circular(999),
          ),
          child: AnimatedAlign(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOutCubic,
            alignment: value ? Alignment.centerRight : Alignment.centerLeft,
            child: Container(
              width: 20,
              height: 20,
              decoration: BoxDecoration(
                color: value
                    ? contrastingOnColor(cs.primary)
                    : Colors.white.withValues(alpha: 0.85),
                shape: BoxShape.circle,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ColorDot extends StatelessWidget {
  const _ColorDot({
    required this.color,
    required this.selected,
    required this.onTap,
    this.tooltip,
  });

  final Color color;
  final bool selected;
  final VoidCallback onTap;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final dot = InkWell(
      customBorder: const CircleBorder(),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        width: 28,
        height: 28,
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          border: Border.all(
            color: selected
                ? Colors.white
                : Colors.white.withValues(alpha: 0.16),
            width: selected ? 2.4 : 1,
          ),
          boxShadow: selected
              ? [
                  BoxShadow(
                    color: color.withValues(alpha: 0.55),
                    blurRadius: 10,
                  ),
                ]
              : null,
        ),
        child: selected
            ? Icon(
                Icons.check_rounded,
                size: 15,
                color: contrastingOnColor(color),
              )
            : null,
      ),
    );
    return tooltip == null ? dot : Tooltip(message: tooltip!, child: dot);
  }
}

const List<Color> _rainbowPaletteSweep = <Color>[
  Color(0xFFFF5C9A),
  Color(0xFFFF8A3D),
  Color(0xFFF5C542),
  Color(0xFF3FBF7F),
  Color(0xFF38BDF8),
  Color(0xFF8B6CFF),
  Color(0xFFD946EF),
  Color(0xFFFF5C9A),
];

class _PipetteDotButton extends StatelessWidget {
  const _PipetteDotButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Tooltip(
      message: tr('Пипетка'),
      child: Material(
        color: cs.surfaceContainerHighest,
        shape: CircleBorder(
          side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.45)),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          customBorder: const CircleBorder(),
          onTap: onTap,
          child: SizedBox.square(
            dimension: 28,
            child: Icon(
              Icons.colorize_rounded,
              size: 15,
              color: cs.onSurface,
            ),
          ),
        ),
      ),
    );
  }
}

class _CustomDotButton extends StatelessWidget {
  const _CustomDotButton({
    required this.selected,
    required this.onTap,
    this.customColor,
    this.tooltip,
  });

  final bool selected;
  final Color? customColor;
  final VoidCallback onTap;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final showCustomFill = selected && customColor != null;
    final child = InkWell(
      customBorder: const CircleBorder(),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        width: 28,
        height: 28,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: showCustomFill ? customColor : null,
          gradient: showCustomFill
              ? null
              : const SweepGradient(colors: _rainbowPaletteSweep),
          border: Border.all(
            color: selected
                ? Colors.white
                : Colors.white.withValues(alpha: 0.24),
            width: selected ? 2.4 : 1.0,
          ),
          boxShadow: showCustomFill
              ? [
                  BoxShadow(
                    color: customColor!.withValues(alpha: 0.50),
                    blurRadius: 10,
                  ),
                ]
              : null,
        ),
        child: Center(
          child: Icon(
            showCustomFill ? Icons.check_rounded : Icons.palette_rounded,
            size: 15,
            color: showCustomFill
                ? contrastingOnColor(customColor!)
                : Colors.white,
          ),
        ),
      ),
    );
    return tooltip == null ? child : Tooltip(message: tooltip!, child: child);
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
    if (tracks.isEmpty) {
      return Text(
        tr('Добавьте треки в избранное или послушайте музыку, чтобы выбрать обложку'),
        style: TextStyle(
          fontSize: 12,
          color: Colors.white.withValues(alpha: 0.52),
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
                  color: DesktopTokens.s3,
                  borderRadius: BorderRadius.circular(10),
                ),
                foregroundDecoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: isSel
                        ? cs.primary
                        : Colors.white.withValues(alpha: 0.12),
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

class _ShellMiniPreview extends StatelessWidget {
  const _ShellMiniPreview({required this.gradient, required this.accent});

  final AppGradient gradient;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isOff = gradient.mode == 'off';
    final vivid = !isOff && gradient.vivid;
    Color baseGlow;
    if (isOff) {
      baseGlow = Colors.transparent;
    } else if (gradient.mode == 'color') {
      baseGlow = (gradient.color ?? accent).withValues(alpha: vivid ? 0.78 : 0.34);
    } else {
      baseGlow = accent.withValues(alpha: vivid ? 0.64 : 0.28);
    }
    final secondaryGlow = Color.lerp(
      gradient.color ?? accent,
      cs.tertiary,
      0.42,
    )!
        .withValues(alpha: vivid ? 0.50 : 0.0);

    final artUrl =
        (gradient.mode == 'pinned' || gradient.mode == 'track')
            ? gradient.art
            : null;

    return Container(
      height: 112,
      decoration: BoxDecoration(
        color: isOff ? cs.surface : const Color(0xFF0C0D10),
        borderRadius: BorderRadius.circular(14),
      ),
      foregroundDecoration: BoxDecoration(
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: vivid
              ? Colors.white.withValues(alpha: 0.16)
              : cs.outlineVariant.withValues(alpha: 0.28),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(0.5),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(13.5),
          child: Stack(
            fit: StackFit.expand,
            children: [
          if (!isOff && artUrl != null && artUrl.isNotEmpty && !_inWidgetTest)
            SoftBlurredCover(url: artUrl, opacity: vivid ? 0.68 : 0.38),
          if (!isOff)
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  center: const Alignment(-0.55, -0.45),
                  radius: vivid ? 1.55 : 1.4,
                  colors: [
                    baseGlow,
                    vivid ? const Color(0x660D0E12) : const Color(0xCC0D0E12),
                  ],
                ),
              ),
            ),
          if (vivid)
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  center: const Alignment(0.75, -0.55),
                  radius: 1.2,
                  colors: [secondaryGlow, Colors.transparent],
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.all(10),
            child: Column(
              children: [
                Expanded(
                  child: Row(
                    children: [
                      Container(
                        width: 44,
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.05),
                          borderRadius: BorderRadius.circular(8),
                        ),
                        padding: const EdgeInsets.all(6),
                        child: Column(
                          children: [
                            Container(
                              height: 6,
                              decoration: BoxDecoration(
                                color: accent,
                                borderRadius: BorderRadius.circular(4),
                              ),
                            ),
                            const SizedBox(height: 5),
                            for (var k = 0; k < 3; k++) ...[
                              Container(
                                height: 5,
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.14),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                              const SizedBox(height: 4),
                            ],
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Container(
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.03),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          padding: const EdgeInsets.all(8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Container(
                                width: 90,
                                height: 8,
                                decoration: BoxDecoration(
                                  color: Colors.white.withValues(alpha: 0.72),
                                  borderRadius: BorderRadius.circular(4),
                                ),
                              ),
                              const SizedBox(height: 8),
                              Row(
                                children: [
                                  for (var j = 0; j < 3; j++) ...[
                                    Container(
                                      width: 28,
                                      height: 28,
                                      decoration: BoxDecoration(
                                        color: j == 0
                                            ? accent.withValues(alpha: 0.45)
                                            : Colors.white
                                                .withValues(alpha: 0.12),
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                  ],
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 6),
                Container(
                  height: 18,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.07),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          color: accent,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Container(
                          height: 3,
                          decoration: BoxDecoration(
                            color: Colors.white.withValues(alpha: 0.18),
                            borderRadius: BorderRadius.circular(2),
                          ),
                          alignment: Alignment.centerLeft,
                          child: FractionallySizedBox(
                            widthFactor: 0.45,
                            child: Container(
                              decoration: BoxDecoration(
                                color: accent,
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
        ),
      ),
    );
  }
}

class _WaveChoiceCard extends StatelessWidget {
  const _WaveChoiceCard({
    required this.label,
    required this.icon,
    required this.accent,
    required this.selected,
    required this.onTap,
    this.locked = false,
  });

  final String label;
  final IconData icon;
  final Color accent;
  final bool selected;
  final bool locked;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 9),
        decoration: BoxDecoration(
          color: selected
              ? accent.withValues(alpha: 0.2)
              : Colors.white.withValues(alpha: 0.045),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected
                ? accent.withValues(alpha: 0.7)
                : Colors.white.withValues(alpha: 0.08),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 16,
              color: locked
                  ? Colors.white38
                  : (selected ? accent : Colors.white70),
            ),
            const SizedBox(width: 7),
            Text(
              label,
              style: TextStyle(
                fontSize: 13,
                fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                color: locked
                    ? Colors.white38
                    : (selected
                        ? const Color(0xFFF5F6F8)
                        : Colors.white.withValues(alpha: 0.82)),
              ),
            ),
          ],
        ),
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
  return Theme(
    data: desktopSolidDialogTheme(context),
    child: Dialog(
      backgroundColor: DesktopTokens.dialogSurface(context),
      surfaceTintColor: Colors.transparent,
      shape: DesktopTokens.dialogShape(context),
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
                              color: Colors.white.withValues(alpha: 0.16),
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
                            color: Colors.white.withValues(alpha: 0.12),
                          ),
                        ),
                      ),
                      Positioned(
                        left: (vx - 11).clamp(0.0, w - 22),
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

class _DesktopKeybindsDialog extends StatelessWidget {
  const _DesktopKeybindsDialog({this.onQuitApp});

  final VoidCallback? onQuitApp;

  @override
  Widget build(BuildContext context) {
    final binds = [
      (keys: 'Space', desc: tr('Воспроизведение / пауза')),
      (keys: '← / →', desc: tr('Предыдущий / следующий трек')),
      (keys: '↑ / ↓', desc: tr('Громкость')),
      (keys: 'M', desc: tr('Включить / выключить звук')),
      (keys: 'Ctrl + K / /', desc: tr('Быстрый поиск')),
      (keys: 'Esc', desc: tr('Закрыть панель или диалог')),
    ];
    return _buildSettingsDialog(
      context,
      maxWidth: 460,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
              Row(
                children: [
                  const Icon(Icons.keyboard_rounded, size: 20),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      tr('Горячие клавиши'),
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
              for (final b in binds)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 7),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          b.desc,
                          style: const TextStyle(fontSize: 13.5),
                        ),
                      ),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.white.withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: Colors.white.withValues(alpha: 0.14),
                          ),
                        ),
                        child: Text(
                          b.keys,
                          style: const TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                            fontFamily: 'monospace',
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              if (onQuitApp != null) ...[
                const SizedBox(height: 16),
                Divider(color: Colors.white.withValues(alpha: 0.08)),
                const SizedBox(height: 8),
                Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    TextButton.icon(
                      onPressed: onQuitApp,
                      style: TextButton.styleFrom(
                        foregroundColor: DesktopTokens.err,
                      ),
                      icon: const Icon(
                        Icons.power_settings_new_rounded,
                        size: 18,
                      ),
                      label: Text(tr('Выйти из приложения')),
                    ),
                    FilledButton.tonal(
                      onPressed: () => Navigator.of(context).pop(),
                      child: Text(tr('Закрыть')),
                    ),
                  ],
                ),
              ],
            ],
          ),
    );
  }
}

class _DesktopWaveBansDialog extends StatelessWidget {
  const _DesktopWaveBansDialog();

  @override
  Widget build(BuildContext context) {
    return _buildSettingsDialog(
      context,
      maxWidth: 460,
      maxHeight: 520,
      child: ValueListenableBuilder<List<WaveBanEntry>>(
            valueListenable: waveBans,
            builder: (_, bans, _) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    const Icon(Icons.block_rounded, size: 20),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        tr('Скрытые исполнители'),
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
                if (bans.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 28),
                    child: Center(
                      child: Text(
                        tr('Вы никого не скрывали из Моей волны'),
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.6),
                        ),
                      ),
                    ),
                  )
                else
                  Flexible(
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: bans.length,
                      separatorBuilder: (_, _) => Divider(
                        height: 1,
                        color: Colors.white.withValues(alpha: 0.06),
                      ),
                      itemBuilder: (_, i) {
                        final entry = bans[i];
                        return ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(entry.name),
                          trailing: TextButton(
                            onPressed: () => unbanWaveArtist(
                              entry.ak,
                              artist: entry.name,
                            ),
                            child: Text(tr('Вернуть')),
                          ),
                        );
                      },
                    ),
                  ),
              ],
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
                        await onSelect(name);
                        if (context.mounted) Navigator.of(context).pop();
                      },
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 12,
                        ),
                        decoration: BoxDecoration(
                          color: active
                              ? cs.primary.withValues(alpha: 0.16)
                              : Colors.white.withValues(alpha: 0.04),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: active
                                ? cs.primary.withValues(alpha: 0.6)
                                : Colors.white.withValues(alpha: 0.08),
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
                  child: Center(child: CircularProgressIndicator()),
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
                          Divider(color: Colors.white.withValues(alpha: 0.08)),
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
    if (q.trim().isEmpty) {
      setState(() => _results = const []);
      return;
    }
    if (_inWidgetTest) return;
    _debounce = Timer(const Duration(milliseconds: 280), () async {
      setState(() => _searching = true);
      try {
        final list = await searchPeople(q.trim());
        if (mounted) setState(() => _results = list);
      } catch (_) {
      } finally {
        if (mounted) setState(() => _searching = false);
      }
    });
  }

  String _targetOf(ProfileUser u) =>
      (u.username != null && u.username!.isNotEmpty) ? u.username! : 'id:${u.id}';

  Widget _userTile(ProfileUser u, Widget action) {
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
                color: Colors.white.withValues(alpha: 0.55),
              ),
            )
          : null,
      trailing: action,
      onTap: () => widget.onOpenUser(_targetOf(u)),
    );
  }

  @override
  Widget build(BuildContext context) {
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
                  child: Center(child: CircularProgressIndicator()),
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
                                  color: Colors.white.withValues(alpha: 0.55),
                                ),
                              ),
                            ),
                          )
                        else
                          for (final u in _results)
                            _userTile(
                              u,
                              FilledButton.tonal(
                                onPressed: () async {
                                  await Api.instance.addFriend(_targetOf(u));
                                  invalidateProfileCache();
                                  await _load();
                                },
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
                              color: Colors.white.withValues(alpha: 0.6),
                            ),
                          ),
                          for (final u in _friends.incoming)
                            _userTile(
                              u,
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  FilledButton.tonal(
                                    onPressed: () async {
                                      await Api.instance.addFriend(
                                        _targetOf(u),
                                      );
                                      invalidateProfileCache();
                                      await _load();
                                    },
                                    child: Text(tr('Принять')),
                                  ),
                                  const SizedBox(width: 4),
                                  IconButton(
                                    tooltip: tr('Отклонить'),
                                    onPressed: () async {
                                      await Api.instance.removeFriend(
                                        _targetOf(u),
                                      );
                                      invalidateProfileCache();
                                      await _load();
                                    },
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
                              color: Colors.white.withValues(alpha: 0.6),
                            ),
                          ),
                          for (final u in _friends.friends)
                            _userTile(
                              u,
                              TextButton(
                                onPressed: () async {
                                  await Api.instance.removeFriend(
                                    _targetOf(u),
                                  );
                                  invalidateProfileCache();
                                  await _load();
                                },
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
                                  color: Colors.white.withValues(alpha: 0.55),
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
          ? Image.network(
              url!,
              width: size,
              height: size,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => fallback(),
            )
          : fallback(),
    );
  }
}
