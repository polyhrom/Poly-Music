// Настройки: M3 Expressive grouped settings with dedicated folder subpages.
import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'dart:async' show unawaited;

import 'account_page.dart';
import 'anim_settings.dart';
import 'aod_studio.dart';
import 'api.dart';
import 'app_gradient.dart'
    show
        AppGradient,
        GradientPicker,
        appGradient,
        gradientColors,
        loadAppGradient,
        resolvePinnedShowcaseArt,
        saveAppGradient,
        syncAccentToProfileTheme;
import 'app_icon.dart' show IconPicker, loadIconSettings;
import 'artist_page.dart' show downloadsVersion;
import 'audio.dart'
    show
        NextTrackPrefetchMode,
        nextTrackPrefetchMode,
        nextTrackPrefetchModeSettingKey,
        setNextTrackPrefetchMode;
import 'avatar.dart';
import 'color_pipette.dart'
    show
        buildColorToolButtons,
        colorToHex,
        contrastingOnColor,
        isHexColorString,
        openScreenOrImagePipette,
        parseHexColor,
        showCustomColorDialog;
import 'confirm_dialog.dart';
import 'downloads_page.dart';
import 'feedback_sheet.dart';
import 'i18n.dart';
import 'import_page.dart';
import 'lava_glass.dart' show LavaGlassPalette;
import 'library_page.dart' show playlistsVersion, sleepTimerSheet;
import 'main.dart' show audio, startupReport;
import 'music_folder.dart';
import 'notifications.dart' show NotificationSettingsPage;
import 'offline_manager.dart';
import 'player_extras.dart' show PillSwitch, equalizerSheet;
import 'poly_minimal_icons.dart';
import 'poly_settings_controls.dart';
import 'profile_page.dart' show openPrivacySettings;
import 'profile_theme_source_card.dart' show ProfileThemeSourcePanel;
import 'smart_wave.dart'
    show
        setWaveDurationFilter,
        setWaveMood,
        setWaveShowStreak,
        smartWave,
        waveDurationFilter,
        waveMood,
        waveShowStreak;
import 'track_radio.dart'
    show
        setTrackRadioDiscoveryMode,
        setTrackRadioFilterVariants,
        setTrackRadioLiveAdapt,
        setTrackRadioSeamless,
        trackRadioDiscoveryMode,
        trackRadioFilterVariants,
        trackRadioLiveAdapt,
        trackRadioSeamless;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart';
import 'sync.dart' show lastSync;
import 'theme_orb_studio.dart'
    show MobileThemePresetLauncher, ThemeOrbStudioPage;
import 'theme.dart'
    show
        PolyThemePreset,
        accents,
        activePresetAccentOverride,
        activeThemePreset,
        customThemePresetId,
        defaultThemePresetId,
        flowDarkPresetId,
        flowLightPresetId,
        harmonizedCompanionHue,
        isFlowSurfacePreset,
        polyThemePresets,
        presetById,
        resolveAccentColor,
        themeAccent,
        themePreset,
        wallpaperColors,
        wallpaperSeed;
import 'updater.dart';
import 'wave_sheet.dart' show StreakFireIcon, showWaveSheet;
import 'year_review_data.dart' show canOpenYearReview, isYearReviewWindowOpen;
import 'year_review_page.dart' show openYearReview;

/// «Вибрация при нажатиях» (default on), persisted in the engine settings.
final hapticsOn = ValueNotifier<bool>(true);

/// «Инкогнито» (default off): don't record listens, stats or search history.
final incognitoOn = ValueNotifier<bool>(false);

/// Listening cache on (default) / off.
final cacheOn = ValueNotifier<bool>(true);

void _safeOnPrefetchPolicyChanged({bool invalidateCache = false}) {
  try {
    audio.onPrefetchPolicyChanged(invalidateCache: invalidateCache);
  } catch (_) {}
}

String _streamKbps = '0';

Future<void> loadSettings() async {
  Future<String?> safeGet(String key) =>
      getSetting(key: key).catchError((_) => null);

  final fetchPalette =
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  final results = await Future.wait<dynamic>([
    safeGet('ui_haptics'), // 0
    fetchPalette
        ? DynamicColorPlugin.getCorePalette().catchError((_) => null)
        : Future<dynamic>.value(null), // 1
    safeGet('ui_accent'), // 2
    safeGet('ui_theme_preset'), // 3
    safeGet('flow_theme_rollout_v1'), // 4
    safeGet('incognito'), // 5
    safeGet('cache_enabled'), // 6
    safeGet('cache_limit_mb'), // 7
    safeGet('stream_kbps'), // 8
    safeGet('stream_kbps_migrated_v2'), // 9
    safeGet(nextTrackPrefetchModeSettingKey), // 10
    loadIconSettings().catchError((_) {}), // 11
    loadAppGradient().catchError((_) {}), // 12
    loadAnimQuality().catchError((_) {}), // 13
    loadAutoUpdateSetting().catchError((_) {}), // 14
    loadLang().catchError((_) {}), // 15
  ]);

  hapticsOn.value = (results[0] as String?) != '0';
  final palette = results[1];
  if (palette != null) {
    try {
      wallpaperSeed = Color((palette as dynamic).primary.get(40) as int);
      wallpaperColors.value = true;
    } catch (_) {
      wallpaperColors.value = false;
    }
  } else {
    wallpaperColors.value = false;
  }

  final rawAccent = results[2] as String?;
  var savedPreset = results[3] as String?;
  final flowRolledOut = results[4] as String?;
  final forceFlowRollout = flowRolledOut != '1';
  final pendingWrites = <Future<void>>[];

  if (forceFlowRollout) {
    // One-time rollout for both fresh installs and updaters from legacy themes:
    // switch everyone who isn't already on Flow Matrix / Flow Paper onto Flow Matrix
    // so users see the new Flow design immediately. Subsequent manual picks in
    // "All themes" are preserved because `flow_theme_rollout_v1` stays '1'.
    final alreadyFlow = savedPreset != null && isFlowSurfacePreset(savedPreset);
    if (!alreadyFlow) {
      savedPreset = flowDarkPresetId;
      pendingWrites.add(
        setSetting(key: 'ui_theme_preset', value: flowDarkPresetId)
            .catchError((_) {}),
      );
      final flowAccent = presetById(flowDarkPresetId)!.accentHex;
      pendingWrites.add(
        setSetting(key: 'ui_accent', value: flowAccent).catchError((_) {}),
      );
    }
    pendingWrites.add(
      setSetting(key: 'flow_theme_rollout_v1', value: '1').catchError((_) {}),
    );
  }
  if (savedPreset == customThemePresetId) {
    themePreset.value = customThemePresetId;
  } else if (savedPreset != null && presetById(savedPreset) != null) {
    themePreset.value = savedPreset;
  } else {
    themePreset.value = defaultThemePresetId;
  }
  final fallbackAccent =
      presetById(themePreset.value)?.accentHex ?? '#00D2FF';
  final accent = isFlowSurfacePreset(themePreset.value)
      ? fallbackAccent
      : (rawAccent ?? fallbackAccent);
  themeAccent.value =
      accent == 'system' && !wallpaperColors.value ? fallbackAccent : accent;

  if (forceFlowRollout &&
      isFlowSurfacePreset(themePreset.value) &&
      (appGradient.value.mode != 'off' || appGradient.value.vivid)) {
    pendingWrites.add(
      saveAppGradient(
        appGradient.value.copyWith(mode: 'off', vivid: false),
      ).catchError((_) {}),
    );
  }

  incognitoOn.value = (results[5] as String?) == '1';
  cacheOn.value = (results[6] as String?) != '0';
  nextTrackPrefetchMode.value =
      NextTrackPrefetchMode.parse(results[10] as String?);
  final cl = int.tryParse((results[7] as String?) ?? '') ?? 2048;
  var skRaw = results[8] as String?;
  final migratedV2 = results[9] as String?;
  if (migratedV2 != '1') {
    // In 1.5.59–1.5.63 the "Высокое (320 kbps)" dropdown mistakenly saved '128',
    // capping YouTube below itag 140 (~130 kbps) and dropping to 48 kbps HE-AAC.
    // Upgrade legacy '128' back to '0' (best available) once so affected users
    // recover immediately after updating without touching Settings.
    if (skRaw == '128') {
      skRaw = '0';
      pendingWrites.add(
        setSetting(key: 'stream_kbps', value: '0').catchError((_) {}),
      );
    }
    pendingWrites.add(
      setSetting(key: 'stream_kbps_migrated_v2', value: '1')
          .catchError((_) {}),
    );
  }
  _streamKbps = switch (skRaw) {
    '160' || '128' => '160',
    '64' => '64',
    _ => '0',
  };
  final sk = int.tryParse(_streamKbps) ?? 0;

  pendingWrites.addAll([
    setCacheEnabled(on_: cacheOn.value).catchError((_) {}),
    setCacheLimitMb(mb: BigInt.from(cl)).catchError((_) {}),
    setStreamQuality(maxKbps: sk).catchError((_) {}),
  ]);
  await Future.wait<void>(pendingWrites);
}

/// A light tick for buttons and taps (when enabled).
void tick() {
  if (!kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux ||
          defaultTargetPlatform == TargetPlatform.macOS)) {
    return;
  }
  if (hapticsOn.value) HapticFeedback.selectionClick();
}

/// Minimalist bare monochrome icon for Settings V9 rows (no heavy M3 boxes).
class SettingsIcon extends StatelessWidget {
  const SettingsIcon(this.icon, {super.key});
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    return SizedBox(
      width: 24,
      height: 24,
      child: Center(
        child: Icon(
          icon,
          size: 19,
          color: ink.withValues(alpha: isDark ? 0.56 : 0.60),
        ),
      ),
    );
  }
}

/// Crisp 1px architectural hairline divider between settings rows.
Widget settingsDivider(ColorScheme cs) {
  final isDark = cs.brightness == Brightness.dark;
  final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
  return Divider(
    height: 1,
    thickness: 1,
    color: ink.withValues(alpha: isDark ? 0.09 : 0.11),
  );
}

/// Borderless pure-canvas Settings V9 group with uppercase micro-kicker & hairlines.
class SettingsGroup extends StatelessWidget {
  const SettingsGroup({super.key, required this.title, required this.rows});
  final String title;
  final List<Widget> rows;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF111214);
    final ink3 = ink.withValues(alpha: isDark ? 0.36 : 0.42);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 22, 4, 8),
          child: Text(
            title.toUpperCase(),
            style: TextStyle(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              letterSpacing: 1.35,
              color: ink3,
            ),
          ),
        ),
        Column(children: rows),
      ],
    );
  }
}

Widget _constrainSettingsBody(BuildContext context, Widget list) {
  final w = MediaQuery.sizeOf(context).width;
  if (w < 680) return list;
  return Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 680), child: list),
  );
}

String _accentLabel(String id) {
  if (isHexColorString(id)) {
    return '${tr('Свой цвет')} · ${id.toUpperCase()}';
  }
  return switch (id) {
    'indigo' => tr('Индиго'),
    'blue' => tr('Синий'),
    'sky' => tr('Небесный'),
    'teal' => tr('Бирюзовый'),
    'green' => tr('Изумруд'),
    'lime' => tr('Лайм'),
    'amber' => tr('Янтарный'),
    'orange' => tr('Оранжевый'),
    'crimson' => tr('Алый'),
    'pink' => tr('Розовый'),
    'magenta' => tr('Пурпурный'),
    'system' => tr('Обои телефона'),
    _ => tr('Фиолетовый'),
  };
}

String _sleepSubtitle() {
  final at = audio.sleepAt;
  if (at != null) {
    final h = at.hour.toString().padLeft(2, '0');
    final m = at.minute.toString().padLeft(2, '0');
    return tr('До {t}').replaceAll('{t}', '$h:$m');
  }
  final n = audio.sleepAfterTracks;
  if (n != null) return tr('Ещё {n} трек(а/ов)').replaceAll('{n}', '$n');
  return tr('Выключен');
}

/// A setting row whose choice (a PillSwitch) sits cleanly below its title/subtitle.
class _Choice extends StatelessWidget {
  const _Choice({required this.icon, required this.title, this.subtitle, required this.child});
  final IconData icon;
  final String title;
  final String? subtitle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final narrow = MediaQuery.sizeOf(context).width < 360;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ListTile(
          tileColor: Colors.transparent,
          leading: SettingsIcon(icon),
          title: Text(title),
          subtitle: subtitle == null ? null : Text(subtitle!),
        ),
        Padding(padding: EdgeInsets.fromLTRB(narrow ? 12 : 16, 0, narrow ? 12 : 16, 14), child: child),
      ],
    );
  }
}

/// Folder subpage: Оформление и иконка (Flow Surface parity).
class ThemeSettingsPage extends StatelessWidget {
  const ThemeSettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final narrow = MediaQuery.sizeOf(context).width < 380;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flow = isFlowSurfacePreset();
    final bg = flow ? (isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE)) : null;
    return Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        backgroundColor: bg,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        title: Text(tr('Оформление и иконка')),
      ),
      body: _constrainSettingsBody(
        context,
        ValueListenableBuilder<String>(
          valueListenable: themePreset,
          builder: (context, _, _) {
            final isLegacy = !isFlowSurfacePreset();
            return ListView(
              padding: EdgeInsets.fromLTRB(narrow ? 12 : 16, 0, narrow ? 12 : 16, 32),
              children: [
                SettingsGroup(
                  title: tr('Библиотека тем'),
                  rows: [
                    MobileThemePresetLauncher(
                      onTap: () {
                        tick();
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => const _MobileThemeLibraryPage(),
                          ),
                        );
                      },
                    ),
                  ],
                ),
                if (isLegacy) ...[
                  SettingsGroup(title: tr('Цветокор темы'), rows: const [AccentPicker()]),
                  SettingsGroup(title: tr('Градиентный фон'), rows: const [GradientPicker()]),
                ],
                SettingsGroup(title: tr('Профиль'), rows: const [ProfileThemeSourcePanel(desktop: false)]),
                SettingsGroup(title: tr('Иконка на главном экране'), rows: const [IconPicker()]),
                if (!kIsWeb)
                  SettingsGroup(
                    title: 'Always-On Display',
                    rows: [
                      ValueListenableBuilder<AodConfig>(
                        valueListenable: AodService.instance.config,
                        builder: (context, aodCfg, _) => ListTile(
                          tileColor: Colors.transparent,
                          contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                          leading: const SettingsIcon(Icons.aod_rounded),
                          title: const Text('Always-On Display (AOD)'),
                          subtitle: Text(
                            '${aodModeLabel(aodCfg.mode)} · ${aodTintLabel(aodCfg.tint)}',
                          ),
                          trailing: PolyMinimalIcon(
                            PolyIconKind.chevronRight,
                            size: 16,
                            color: Theme.of(context).colorScheme.onSurfaceVariant,
                          ),
                          onTap: () {
                            tick();
                            Navigator.of(context).push(
                              MaterialPageRoute(builder: (_) => const AodStudioPage()),
                            );
                          },
                        ),
                      ),
                    ],
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

Widget _mobileSubPageHeader(
  BuildContext context, {
  required String backLabel,
  required String title,
  String? subtitle,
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
              side: BorderSide(color: ink.withValues(alpha: 0.12), width: 1),
            ),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: () {
                tick();
                Navigator.of(context).maybePop();
              },
              child: Padding(
                padding: const EdgeInsets.fromLTRB(10, 6, 13, 6),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.arrow_back_rounded,
                      size: 15,
                      color: ink.withValues(alpha: 0.82),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      backLabel,
                      style: TextStyle(
                        fontSize: 12.2,
                        fontWeight: FontWeight.w500,
                        color: ink.withValues(alpha: 0.86),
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
      if (subtitle != null && subtitle.isNotEmpty) ...[
        const SizedBox(height: 3),
        Text(
          subtitle,
          style: TextStyle(
            fontSize: 12.6,
            color: ink.withValues(alpha: 0.54),
          ),
        ),
      ],
    ],
  );
}

/// Mobile «Библиотека тем» subpage: preserves all 9 classic [ThemePresetPicker] cards
/// intact, with conditional «Цвета и фон →» shortcut ONLY for legacy (non-Flow) themes.
class _MobileThemeLibraryPage extends StatelessWidget {
  const _MobileThemeLibraryPage();

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: themePreset,
      builder: (context, _, _) {
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final flow = isFlowSurfacePreset();
        final isLegacy = !flow;
        final bg = flow
            ? (isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE))
            : Theme.of(context).colorScheme.surface;
        final ink = isDark ? Colors.white : const Color(0xFF101012);

        return Scaffold(
          backgroundColor: bg,
          body: SafeArea(
            child: _constrainSettingsBody(
              context,
              ListView(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
                children: [
                  _mobileSubPageHeader(
                    context,
                    backLabel: tr('Настройки'),
                    title: tr('Библиотека тем'),
                    subtitle: isLegacy
                        ? tr('Выбран классический стиль — цвет и фон можно настроить отдельно')
                        : tr('Выберите стиль интерфейса'),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (isLegacy) ...[
                          Material(
                            color: ink.withValues(alpha: isDark ? 0.055 : 0.045),
                            shape: StadiumBorder(
                              side: BorderSide(
                                color: ink.withValues(alpha: 0.14),
                                width: 1,
                              ),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: InkWell(
                              onTap: () {
                                tick();
                                Navigator.of(context).push(
                                  MaterialPageRoute<void>(
                                    builder: (_) => const _LegacyAppearancePage(),
                                  ),
                                );
                              },
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 11,
                                  vertical: 6,
                                ),
                                child: Text(
                                  '${tr('Цвета и фон')} →',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: ink.withValues(alpha: 0.90),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                        ],
                        Material(
                          color: ink.withValues(alpha: isDark ? 0.055 : 0.045),
                          shape: StadiumBorder(
                            side: BorderSide(
                              color: ink.withValues(alpha: 0.14),
                              width: 1,
                            ),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            onTap: () {
                              tick();
                              Navigator.of(context).push(
                                MaterialPageRoute<void>(
                                  builder: (_) => const ThemeOrbStudioPage(),
                                ),
                              );
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 6,
                              ),
                              child: Text(
                                '3D',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: ink.withValues(alpha: 0.86),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 16),
                  const ThemePresetPicker(desktop: true),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Redesigned legacy-only «Цвета и фон» subpage matching Desktop Flow Surface:
/// always-visible «↺ Сбросить» button, 22×22 square swatches, monochrome pipette & `#`
/// buttons, `PolySettingsDropdown` background mode, `PolySettingsSwitch` vivid toggle,
/// and zero blurry purple mini-preview.
class _LegacyAppearancePage extends StatefulWidget {
  const _LegacyAppearancePage();

  @override
  State<_LegacyAppearancePage> createState() => _LegacyAppearancePageState();
}

class _LegacyAppearancePageState extends State<_LegacyAppearancePage> {
  Future<void> _saveAccent(String id) async {
    themeAccent.value = id;
    try {
      await setSetting(key: 'ui_accent', value: id);
    } catch (_) {}
    unawaited(syncAccentToProfileTheme(id));
    tick();
  }

  Future<void> _resetAllAppearance() async {
    final active = activeThemePreset();
    if (active != null) {
      themeAccent.value = active.accentHex;
      try {
        await setSetting(key: 'ui_accent', value: active.accentHex);
      } catch (_) {}
      unawaited(syncAccentToProfileTheme(active.accentHex));
    }
    final g = appGradient.value;
    if (g.mode != 'off' || g.vivid) {
      await saveAppGradient(g.copyWith(mode: 'off', vivid: false));
    }
    tick();
    if (mounted) {
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(tr('Оформление сброшено'))));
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
      nextArt = await resolvePinnedShowcaseArt() ?? nextArt;
    }
    await saveAppGradient(cur.copyWith(mode: mode, art: nextArt));
    tick();
  }

  Widget _swatchSquare({
    required Color color,
    required bool selected,
    required bool isDark,
    required VoidCallback onTap,
    String? tooltip,
  }) {
    final ink = isDark ? Colors.white : const Color(0xFF101012);
    final box = GestureDetector(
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
    );
    return tooltip != null ? Tooltip(message: tooltip, child: box) : box;
  }

  Widget _toolSquare({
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

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.58);
    final bg = isFlowSurfacePreset()
        ? (isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE))
        : cs.surface;

    return Scaffold(
      backgroundColor: bg,
      body: SafeArea(
        child: _constrainSettingsBody(
          context,
          ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
            children: [
              _mobileSubPageHeader(
                context,
                backLabel: tr('Оформление'),
                title: tr('Цвета и фон'),
                subtitle: tr('Стиль темы, акцентный цвет и фоновая подсветка'),
                trailing: Material(
                  color: ink.withValues(alpha: isDark ? 0.055 : 0.045),
                  shape: StadiumBorder(
                    side: BorderSide(
                      color: ink.withValues(alpha: 0.14),
                      width: 1,
                    ),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    key: const ValueKey('legacy_appearance_reset_btn'),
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
                              fontWeight: FontWeight.w600,
                              color: ink.withValues(alpha: 0.88),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              MobileThemePresetLauncher(
                onTap: () {
                  tick();
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const _MobileThemeLibraryPage(),
                    ),
                  );
                },
              ),
              ValueListenableBuilder<String>(
                valueListenable: themePreset,
                builder: (_, _, _) {
                  if (isFlowSurfacePreset()) return const SizedBox.shrink();
                  return SettingsGroup(
                    title: tr('Цветокор темы'),
                    rows: [
                      ListenableBuilder(
                        listenable: Listenable.merge([themePreset, themeAccent]),
                        builder: (_, _) {
                          final currentAccent = themeAccent.value;
                          final active = activeThemePreset();
                          final override = activePresetAccentOverride();
                          final activeName = override != null
                              ? _accentLabel(currentAccent)
                              : (active != null ? tr('Родной цвет') : _accentLabel(currentAccent));
                          final sub = active != null
                              ? '$activeName · ${tr('Меняет цвет темы, сохраняя её стиль')}'
                              : activeName;
                          return Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 14),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    PolyMinimalIcon(PolyIconKind.palette, size: 17, color: ink2),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            tr('Акцентный цвет'),
                                            style: TextStyle(
                                              fontSize: 14,
                                              fontWeight: FontWeight.w600,
                                              color: ink,
                                            ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            sub,
                                            style: TextStyle(fontSize: 11.8, color: ink2),
                                          ),
                                        ],
                                      ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 12),
                                Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  crossAxisAlignment: WrapCrossAlignment.center,
                                  children: [
                                    for (final entry in accents.entries)
                                      _swatchSquare(
                                        color: entry.value,
                                        selected: currentAccent == entry.key,
                                        isDark: isDark,
                                        tooltip: _accentLabel(entry.key),
                                        onTap: () => _saveAccent(entry.key),
                                      ),
                                    Container(
                                      width: 1,
                                      height: 18,
                                      margin: const EdgeInsets.symmetric(horizontal: 2),
                                      color: ink.withValues(alpha: 0.14),
                                    ),
                                    _toolSquare(
                                      isDark: isDark,
                                      tooltip: tr('Пипетка'),
                                      onTap: () async {
                                        final picked = await openScreenOrImagePipette(
                                          context,
                                          initial: resolveAccentColor(currentAccent),
                                        );
                                        if (picked != null && mounted) {
                                          await _saveAccent(colorToHex(picked));
                                        }
                                      },
                                      child: Icon(
                                        Icons.colorize_rounded,
                                        size: 14,
                                        color: ink.withValues(alpha: 0.82),
                                      ),
                                    ),
                                    _toolSquare(
                                      isDark: isDark,
                                      tooltip: tr('Свой цвет'),
                                      onTap: () async {
                                        final picked = await showCustomColorDialog(
                                          context,
                                          initial: resolveAccentColor(currentAccent),
                                        );
                                        if (picked != null && mounted) {
                                          await _saveAccent(colorToHex(picked));
                                        }
                                      },
                                      child: Text(
                                        '#',
                                        style: TextStyle(
                                          fontSize: 12.5,
                                          fontWeight: FontWeight.w700,
                                          color: ink.withValues(alpha: 0.84),
                                        ),
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ),
                          );
                        },
                      ),
                      settingsDivider(cs),
                      ValueListenableBuilder<AppGradient>(
                        valueListenable: appGradient,
                        builder: (_, grad, _) {
                          final activeBgColor = grad.color ?? gradientColors.first;
                          return Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 14),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Row(
                                      children: [
                                        PolyMinimalIcon(PolyIconKind.palette, size: 17, color: ink2),
                                        const SizedBox(width: 12),
                                        Expanded(
                                          child: Column(
                                            crossAxisAlignment: CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                tr('Фон приложения и профиля'),
                                                style: TextStyle(
                                                  fontSize: 14,
                                                  fontWeight: FontWeight.w600,
                                                  color: ink,
                                                ),
                                              ),
                                              const SizedBox(height: 2),
                                              Text(
                                                tr('Единая матовая тема или мягкая подсветка фона'),
                                                style: TextStyle(fontSize: 11.8, color: ink2),
                                              ),
                                            ],
                                          ),
                                        ),
                                        const SizedBox(width: 10),
                                        PolySettingsDropdown<String>(
                                          value: grad.mode,
                                          minMenuWidth: 150,
                                          options: [
                                            PolyDropdownOption(value: 'off', label: tr('Выкл')),
                                            PolyDropdownOption(value: 'color', label: tr('Цвет')),
                                            PolyDropdownOption(value: 'pinned', label: tr('Витрина')),
                                            PolyDropdownOption(
                                              value: 'track',
                                              label: tr('От трека'),
                                            ),
                                          ],
                                          onChanged: _setGradientMode,
                                        ),
                                      ],
                                    ),
                                    if (grad.mode == 'color') ...[
                                      const SizedBox(height: 12),
                                      Wrap(
                                        spacing: 8,
                                        runSpacing: 8,
                                        crossAxisAlignment: WrapCrossAlignment.center,
                                        children: [
                                          for (final c in gradientColors)
                                            _swatchSquare(
                                              color: c,
                                              selected: grad.color?.toARGB32() == c.toARGB32(),
                                              isDark: isDark,
                                              onTap: () async {
                                                await saveAppGradient(
                                                  grad.copyWith(mode: 'color', color: c),
                                                );
                                                tick();
                                              },
                                            ),
                                          Container(
                                            width: 1,
                                            height: 18,
                                            margin: const EdgeInsets.symmetric(horizontal: 2),
                                            color: ink.withValues(alpha: 0.14),
                                          ),
                                          _toolSquare(
                                            isDark: isDark,
                                            tooltip: tr('Пипетка'),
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
                                            child: Icon(
                                              Icons.colorize_rounded,
                                              size: 14,
                                              color: ink.withValues(alpha: 0.82),
                                            ),
                                          ),
                                          _toolSquare(
                                            isDark: isDark,
                                            tooltip: tr('Свой цвет'),
                                            onTap: () async {
                                              final picked = await showCustomColorDialog(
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
                                            child: Text(
                                              '#',
                                              style: TextStyle(
                                                fontSize: 12.5,
                                                fontWeight: FontWeight.w700,
                                                color: ink.withValues(alpha: 0.84),
                                              ),
                                            ),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                              settingsDivider(cs),
                              Padding(
                                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 14),
                                child: Row(
                                  children: [
                                    PolyMinimalIcon(PolyIconKind.flame, size: 17, color: ink2),
                                    const SizedBox(width: 12),
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Text(
                                            tr('Яркий градиент'),
                                            style: TextStyle(
                                              fontSize: 14,
                                              fontWeight: FontWeight.w600,
                                              color: ink,
                                            ),
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            tr('Насыщенное свечение фона и более прозрачное стекло панелей'),
                                            style: TextStyle(fontSize: 11.8, color: ink2),
                                          ),
                                        ],
                                      ),
                                    ),
                                    const SizedBox(width: 10),
                                    PolySettingsSwitch(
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
                                          await saveAppGradient(grad.copyWith(vivid: next));
                                        }
                                        tick();
                                      },
                                    ),
                                  ],
                                ),
                              ),
                            ],
                          );
                        },
                      ),
                    ],
                  );
                },
              ),
              SettingsGroup(
                title: tr('Профиль'),
                rows: const [ProfileThemeSourcePanel(desktop: false)],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Curated dark theme preset gallery shared by mobile & desktop Settings.
class ThemePresetPicker extends StatelessWidget {
  const ThemePresetPicker({super.key, this.desktop = false, this.persist = true});

  final bool desktop;
  final bool persist;

  void _selectPreset(PolyThemePreset p) {
    tick();
    themePreset.value = p.id;
    themeAccent.value = p.accentHex;
    final isFlow = p.id == flowDarkPresetId || p.id == flowLightPresetId;
    if (isFlow && (appGradient.value.mode != 'off' || appGradient.value.vivid)) {
      unawaited(
        saveAppGradient(
          appGradient.value.copyWith(mode: 'off', vivid: false),
        ),
      );
    }
    if (persist) {
      setSetting(key: 'ui_theme_preset', value: p.id);
      setSetting(key: 'ui_accent', value: p.accentHex);
      syncAccentToProfileTheme(p.accentHex);
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([themePreset, themeAccent]),
      builder: (context, _) {
        final activeId = themePreset.value;
        final activeOverride = activePresetAccentOverride();
        return Padding(
          padding: desktop
              ? EdgeInsets.zero
              : const EdgeInsets.fromLTRB(14, 14, 14, 16),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final w = constraints.maxWidth;
              final cols = desktop ? (w >= 620 ? 3 : 2) : (w >= 460 ? 3 : 2);
              const gap = 10.0;
              final cardW = ((w - gap * (cols - 1)) / cols).clamp(118.0, 280.0);
              return Wrap(
                spacing: gap,
                runSpacing: gap,
                children: [
                  for (final p in polyThemePresets)
                    SizedBox(
                      width: cardW,
                      child: _ThemePresetCard(
                        preset: p,
                        selected: activeId == p.id,
                        accentOverride: activeId == p.id ? activeOverride : null,
                        onTap: () => _selectPreset(p),
                      ),
                    ),
                ],
              );
            },
          ),
        );
      },
    );
  }
}

class _ThemePresetCard extends StatelessWidget {
  const _ThemePresetCard({
    required this.preset,
    required this.selected,
    required this.onTap,
    this.accentOverride,
  });

  final PolyThemePreset preset;
  final bool selected;
  final VoidCallback onTap;
  final Color? accentOverride;

  @override
  Widget build(BuildContext context) {
    final primaryCol = accentOverride ?? preset.primary;
    final onPrimaryCol = accentOverride != null
        ? contrastingOnColor(primaryCol)
        : preset.onPrimary;
    final secondaryCol = accentOverride != null
        ? (preset.special
            ? LavaGlassPalette.accentSecondary(accentOverride)
            : HSLColor.fromAHSL(
                1.0,
                harmonizedCompanionHue(
                  HSVColor.fromColor(accentOverride!).hue,
                  22.0,
                ),
                (HSVColor.fromColor(accentOverride!).saturation * 0.68)
                    .clamp(0.0, 0.80),
                0.72,
              ).toColor())
        : preset.tertiary;
    final borderCol = selected
        ? primaryCol
        : preset.outlineVariant.withValues(alpha: 0.72);
    return Material(
      color: preset.surface,
      borderRadius: BorderRadius.circular(18),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        key: ValueKey('theme_preset_${preset.id}'),
        onTap: onTap,
        borderRadius: BorderRadius.circular(18),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.all(11),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: borderCol, width: selected ? 2.0 : 1.0),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Flexible(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
                      decoration: BoxDecoration(
                        color: primaryCol.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        tr(preset.tag),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w800,
                          color: primaryCol,
                        ),
                      ),
                    ),
                  ),
                  if (selected) ...[
                    const SizedBox(width: 4),
                    Icon(Icons.check_circle_rounded, size: 16, color: primaryCol),
                  ],
                ],
              ),
              const SizedBox(height: 8),
              Container(
                height: 36,
                padding: const EdgeInsets.symmetric(horizontal: 8),
                decoration: BoxDecoration(
                  color: preset.special ? null : preset.surfaceContainer,
                  gradient: preset.special
                      ? LinearGradient(
                          begin: Alignment.centerLeft,
                          end: Alignment.centerRight,
                          stops: const [0.0, 0.34, 0.56, 0.78, 1.0],
                          colors: accentOverride != null
                              ? [
                                  const Color(0xFF090A0D),
                                  primaryCol,
                                  LavaGlassPalette.accentBright(accentOverride),
                                  secondaryCol,
                                  const Color(0xFF0A0E16),
                                ]
                              : const [
                                  Color(0xFF090A0D),
                                  Color(0xFFD95820),
                                  Color(0xFFF6D9B6),
                                  Color(0xFF4FA0C4),
                                  Color(0xFF0A0E16),
                                ],
                        )
                      : null,
                  borderRadius: BorderRadius.circular(11),
                  border: Border.all(
                    color: preset.special
                        ? Colors.white.withValues(alpha: 0.16)
                        : preset.outlineVariant.withValues(alpha: 0.65),
                  ),
                ),
                child: Row(
                  children: [
                    _dot(preset.surfaceLow, preset.outlineVariant),
                    const SizedBox(width: 4),
                    _dot(preset.surfaceHigh, preset.outlineVariant),
                    const SizedBox(width: 4),
                    _dot(primaryCol, primaryCol),
                    if (preset.dualAccent || preset.special) ...[
                      const SizedBox(width: 4),
                      _dot(secondaryCol, secondaryCol),
                    ],
                    const Spacer(),
                    Container(
                      width: 20,
                      height: 20,
                      decoration: BoxDecoration(
                        color: preset.special
                            ? const Color(0xFFF3F4F7)
                            : primaryCol,
                        shape: BoxShape.circle,
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        Icons.play_arrow_rounded,
                        size: 13,
                        color: preset.special
                            ? const Color(0xFF0A0B0E)
                            : onPrimaryCol,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              Text(
                preset.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  color: preset.onSurface,
                ),
              ),
              const SizedBox(height: 2),
              Text(
                tr(preset.subtitle),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11,
                  color: preset.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static Widget _dot(Color fill, Color border) => Container(
        width: 11,
        height: 11,
        decoration: BoxDecoration(
          color: fill,
          shape: BoxShape.circle,
          border: Border.all(color: border.withValues(alpha: 0.7), width: 0.8),
        ),
      );
}

class AccentPicker extends StatelessWidget {
  const AccentPicker({super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: Listenable.merge([themeAccent, themePreset]),
      builder: (context, _) {
        final accent = themeAccent.value;
        final activePreset = activeThemePreset();
        final override = activePresetAccentOverride();
        final titleLabel = override != null
            ? _accentLabel(accent)
            : (activePreset != null ? tr('Родной цвет') : _accentLabel(accent));
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const SettingsIcon(Icons.color_lens_rounded),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          titleLabel,
                          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                        ),
                        if (activePreset != null)
                          Text(
                            tr('Меняет цвет темы, сохраняя её стиль'),
                            style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                          ),
                      ],
                    ),
                  ),
                  if (override != null && activePreset != null)
                    TextButton.icon(
                      onPressed: () {
                        tick();
                        themeAccent.value = activePreset.accentHex;
                        setSetting(key: 'ui_accent', value: activePreset.accentHex);
                        syncAccentToProfileTheme(activePreset.accentHex);
                      },
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                        backgroundColor: cs.onSurface.withValues(alpha: 0.07),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(999)),
                      ),
                      icon: Icon(Icons.restart_alt_rounded, size: 15, color: cs.onSurface),
                      label: Text(
                        tr('Сбросить'),
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: cs.onSurface),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 12,
                runSpacing: 10,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (final id in [...accents.keys, if (wallpaperColors.value) 'system'])
                    GestureDetector(
                      onTap: () {
                        tick();
                        themeAccent.value = id;
                        setSetting(key: 'ui_accent', value: id);
                        syncAccentToProfileTheme(id);
                      },
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 180),
                        width: 42,
                        height: 42,
                        padding: const EdgeInsets.all(3),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: accent == id ? cs.onSurface : Colors.transparent, width: 2.2),
                        ),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: accents[id],
                            gradient: id == 'system'
                                ? const SweepGradient(colors: [
                                    Color(0xFF8B6CFF),
                                    Color(0xFF4F8DFF),
                                    Color(0xFF3FBF7F),
                                    Color(0xFFFF8A3D),
                                    Color(0xFFFF5C9A),
                                    Color(0xFF8B6CFF),
                                  ])
                                : null,
                          ),
                          child: id == 'system'
                              ? const Icon(Icons.wallpaper_rounded, size: 16, color: Colors.white)
                              : (accent == id && accents[id] != null
                                  ? Icon(Icons.check_rounded, size: 18, color: contrastingOnColor(accents[id]!))
                                  : null),
                        ),
                      ),
                    ),
                  Container(width: 1, height: 24, color: cs.outlineVariant.withValues(alpha: 0.45)),
                  ...buildColorToolButtons(
                    context: context,
                    currentColor: parseHexColor(accent) ?? resolveAccentColor(accent),
                    isCustomSelected: override != null && isHexColorString(accent),
                    size: 42,
                    onColorPicked: (picked) {
                      tick();
                      final hex = colorToHex(picked);
                      themeAccent.value = hex;
                      setSetting(key: 'ui_accent', value: hex);
                      syncAccentToProfileTheme(hex);
                    },
                  ),
                ],
              ),
              if (wallpaperColors.value) ...[
                const SizedBox(height: 10),
                Text(
                  accent == 'system' ? tr('Цвета берутся из обоев телефона') : tr('Последний кружок — цвета из обоев телефона'),
                  style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}

/// Folder subpage: Звук и переходы (loads persisted stream_kbps and audio_fade).
class PlaybackSettingsPage extends StatefulWidget {
  const PlaybackSettingsPage({super.key});

  @override
  State<PlaybackSettingsPage> createState() => _PlaybackSettingsPageState();
}

class _PlaybackSettingsPageState extends State<PlaybackSettingsPage> {
  String _kbps = _streamKbps;
  int _fadeSec = audio.fadeSec;
  bool _normLoud = audio.normLoudness;

  @override
  void initState() {
    super.initState();
    _loadPersisted();
  }

  Future<void> _loadPersisted() async {
    final sk = await getSetting(key: 'stream_kbps');
    final fd = await getSetting(key: 'audio_fade');
    final nl = await getSetting(key: 'audio_norm_loudness');
    if (!mounted) return;
    setState(() {
      if (sk == '160' || sk == '128' || sk == '64' || sk == '0') {
        _kbps = sk == '128' ? '160' : sk!;
        _streamKbps = _kbps;
      }
      final parsedFade = int.tryParse(fd ?? '');
      if (parsedFade != null && const [0, 3, 6].contains(parsedFade)) {
        _fadeSec = parsedFade;
        audio.fadeSec = parsedFade;
      }
      _normLoud = nl != '0';
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flow = isFlowSurfacePreset();
    final bg = flow ? (isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE)) : null;
    final narrow = MediaQuery.sizeOf(context).width < 380;
    return Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        backgroundColor: bg,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        title: Text(tr('Звук и переходы')),
      ),
      body: _constrainSettingsBody(
        context,
        ListView(
          padding: EdgeInsets.fromLTRB(narrow ? 12 : 16, 0, narrow ? 12 : 16, 32),
          children: [
            SettingsGroup(
              title: tr('Поток и переходы'),
              rows: [
                if (flow) ...[
                  ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    tileColor: Colors.transparent,
                    leading: const SettingsIcon(Icons.high_quality_rounded),
                    title: Text(tr('Качество потока')),
                    subtitle: Text(tr('Для YouTube; влияет и на загрузки')),
                    trailing: PolySettingsDropdown<String>(
                      value: _kbps,
                      minMenuWidth: 185,
                      options: [
                        PolyDropdownOption(value: '0', label: tr('Высокое'), subtitle: tr('Макс. качество')),
                        PolyDropdownOption(value: '160', label: tr('Обычное'), subtitle: '128–160 kbps'),
                        PolyDropdownOption(value: '64', label: tr('Экономия'), subtitle: tr('Мин. трафик')),
                      ],
                      onChanged: (v) {
                        tick();
                        setState(() {
                          _kbps = v;
                          _streamKbps = v;
                        });
                        setSetting(key: 'stream_kbps', value: v);
                        setStreamQuality(maxKbps: int.parse(v));
                        _safeOnPrefetchPolicyChanged(invalidateCache: true);
                      },
                    ),
                  ),
                  settingsDivider(cs),
                  ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    tileColor: Colors.transparent,
                    leading: const SettingsIcon(Icons.graphic_eq_rounded),
                    title: Text(tr('Плавные переходы')),
                    subtitle: Text(tr('Настоящий кроссфейд с наложением треков на стыке')),
                    trailing: PolySettingsDropdown<int>(
                      value: _fadeSec,
                      minMenuWidth: 140,
                      options: [
                        PolyDropdownOption(value: 0, label: tr('Выкл')),
                        PolyDropdownOption(value: 3, label: tr('3 с')),
                        PolyDropdownOption(value: 6, label: tr('6 с')),
                      ],
                      onChanged: (sec) {
                        tick();
                        setState(() {
                          _fadeSec = sec;
                          audio.fadeSec = sec;
                        });
                        setSetting(key: 'audio_fade', value: '$sec');
                      },
                    ),
                  ),
                ] else ...[
                  _Choice(
                    icon: Icons.high_quality_rounded,
                    title: tr('Качество потока'),
                    subtitle: tr('Для YouTube; влияет и на загрузки'),
                    child: PillSwitch(
                      dense: true,
                      items: [(null, tr('Высокое')), (null, tr('Обычное')), (null, tr('Экономия'))],
                      selected: const ['0', '160', '64'].indexOf(_kbps).clamp(0, 2),
                      onChanged: (i) {
                        tick();
                        final v = const ['0', '160', '64'][i];
                        setState(() {
                          _kbps = v;
                          _streamKbps = v;
                        });
                        setSetting(key: 'stream_kbps', value: v);
                        setStreamQuality(maxKbps: int.parse(v));
                        _safeOnPrefetchPolicyChanged(invalidateCache: true);
                      },
                    ),
                  ),
                  settingsDivider(cs),
                  _Choice(
                    icon: Icons.graphic_eq_rounded,
                    title: tr('Плавные переходы'),
                    subtitle: tr('Настоящий кроссфейд с наложением треков на стыке'),
                    child: PillSwitch(
                      dense: true,
                      items: [(null, tr('Выкл')), (null, tr('3 с')), (null, tr('6 с'))],
                      selected: const [0, 3, 6].indexOf(_fadeSec).clamp(0, 2),
                      onChanged: (i) {
                        tick();
                        final sec = const [0, 3, 6][i];
                        setState(() {
                          _fadeSec = sec;
                          audio.fadeSec = sec;
                        });
                        setSetting(key: 'audio_fade', value: '$sec');
                      },
                    ),
                  ),
                ],
                if (!kIsWeb) ...[
                  settingsDivider(cs),
                  ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    tileColor: Colors.transparent,
                    leading: const SettingsIcon(Icons.volume_up_rounded),
                    title: Text(tr('Выравнивание громкости')),
                    subtitle: Text(tr('Одинаковый уровень между YouTube, SoundCloud и файлами')),
                    trailing: PolySettingsSwitch(
                      value: _normLoud,
                      onChanged: (v) async {
                        tick();
                        setState(() => _normLoud = v);
                        await audio.setLoudnessNorm(v);
                      },
                    ),
                    onTap: () async {
                      tick();
                      final next = !_normLoud;
                      setState(() => _normLoud = next);
                      await audio.setLoudnessNorm(next);
                    },
                  ),
                ],
              ],
            ),
            SettingsGroup(
              title: tr('Настройка звука'),
              rows: [
                if (!kIsWeb) ...[
                  ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    tileColor: Colors.transparent,
                    leading: const SettingsIcon(Icons.equalizer_rounded),
                    title: Text(tr('Эквалайзер')),
                    subtitle: Text(tr('Частоты и пресеты звучания')),
                    trailing: PolySettingsButton(
                      label: tr('Открыть'),
                      primary: true,
                      height: 31,
                      onPressed: () {
                        tick();
                        equalizerSheet(context);
                      },
                    ),
                    onTap: () {
                      tick();
                      equalizerSheet(context);
                    },
                  ),
                  settingsDivider(cs),
                ],
                ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                  tileColor: Colors.transparent,
                  leading: const SettingsIcon(Icons.waves_rounded),
                  title: Text(tr('Настройка Моей волны')),
                  subtitle: Text(tr('Настроение, характер и скрытые артисты')),
                  trailing: PolyMinimalIcon(PolyIconKind.chevronRight, size: 16, color: cs.onSurfaceVariant),
                  onTap: () {
                    tick();
                    showWaveSheet(context);
                  },
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Folder subpage: Память и загрузки (offline downloads + playback cache with PillSwitch).
class StorageSettingsPage extends StatefulWidget {
  const StorageSettingsPage({super.key});

  @override
  State<StorageSettingsPage> createState() => _StorageSettingsPageState();
}

class _StorageSettingsPageState extends State<StorageSettingsPage> {
  late Future<(int, double)> _downloads = downloadsSize();
  late Future<(int, double)> _cache = cacheSize();
  int _cacheLimit = 2048;

  static const _limits = [512, 1024, 2048, 4096, 0];

  @override
  void initState() {
    super.initState();
    downloadsVersion.addListener(_onDownloadsChanged);
    getSetting(key: 'cache_limit_mb').then((v) {
      final parsed = int.tryParse(v ?? '');
      if (mounted && parsed != null && _limits.contains(parsed)) {
        setState(() => _cacheLimit = parsed);
      }
    });
  }

  @override
  void dispose() {
    downloadsVersion.removeListener(_onDownloadsChanged);
    super.dispose();
  }

  void _onDownloadsChanged() {
    if (mounted) setState(() => _downloads = downloadsSize());
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flow = isFlowSurfacePreset();
    final bg = flow ? (isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE)) : null;
    final narrow = MediaQuery.sizeOf(context).width < 380;
    final limitIdx = _limits.indexOf(_cacheLimit);
    return Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        backgroundColor: bg,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        title: Text(tr('Память и загрузки')),
      ),
      body: _constrainSettingsBody(
        context,
        ListView(
          padding: EdgeInsets.fromLTRB(narrow ? 12 : 16, 0, narrow ? 12 : 16, 32),
          children: [
            SettingsGroup(
              title: tr('Офлайн-загрузки'),
              rows: [
                if (!kIsWeb) ...[
                  const _SettingsAutoDownloadSection(
                    keyPrefix: 'settings_storage',
                  ),
                ],
                FutureBuilder<(int, double)>(
                  future: _downloads,
                  builder: (context, snap) {
                    final (n, mb) = snap.data ?? (0, 0.0);
                    return ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                      tileColor: Colors.transparent,
                      leading: const SettingsIcon(Icons.download_done_rounded),
                      title: Text(tr('Скачано для офлайна')),
                      subtitle: Text('$n · ${decimal(mb, mb < 10 ? 1 : 0)} ${tr('МБ')} · Music/Poly Music'),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute(builder: (_) => const DownloadsPage()),
                      ),
                      trailing: n == 0
                          ? PolyMinimalIcon(PolyIconKind.chevronRight, size: 16, color: cs.onSurfaceVariant)
                          : PolySettingsButton(
                              label: tr('Очистить'),
                              danger: true,
                              height: 31,
                              onPressed: () async {
                                if (!await showPolyConfirmDialog(
                                  context,
                                  title: tr('Удалить все загрузки?'),
                                  message: tr('Треки останутся в любимом и плейлистах, но без интернета играть не будут.'),
                                )) {
                                  return;
                                }
                                try {
                                  await clearDownloads();
                                } catch (_) {}
                                try {
                                  await clearOfflineIndex();
                                } catch (_) {}
                                try {
                                  await clearMusicFolder();
                                } catch (_) {}
                                try {
                                  await setSetting(key: 'flutter_downloads_v1', value: '');
                                } catch (_) {}
                                OfflineManager.instance.resetForAccountSwitch();
                                downloadsVersion.value++;
                                if (mounted) setState(() => _downloads = downloadsSize());
                              },
                            ),
                    );
                  },
                ),
              ],
            ),
            SettingsGroup(
              title: tr('Кеш прослушиваний'),
              rows: [
                ValueListenableBuilder<bool>(
                  valueListenable: cacheOn,
                  builder: (context, on, _) => ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    tileColor: Colors.transparent,
                    leading: const SettingsIcon(Icons.save_alt_rounded),
                    title: Text(tr('Кешировать прослушанное')),
                    subtitle: Text(tr('Мгновенный старт треков и экономия трафика')),
                    trailing: PolySettingsSwitch(
                      value: on,
                      onChanged: (v) {
                        tick();
                        cacheOn.value = v;
                        setCacheEnabled(on_: v);
                        setSetting(key: 'cache_enabled', value: v ? '1' : '0');
                        _safeOnPrefetchPolicyChanged(invalidateCache: !v);
                      },
                    ),
                  ),
                ),
                if (!kIsWeb) ...[
                  settingsDivider(cs),
                  ValueListenableBuilder<NextTrackPrefetchMode>(
                    valueListenable: nextTrackPrefetchMode,
                    builder: (context, mode, _) => ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                      tileColor: Colors.transparent,
                      leading: const SettingsIcon(Icons.bolt_rounded),
                      title: Text(tr('Предзагрузка следующего трека')),
                      subtitle: Text(
                        tr('Кэширует следующий трек на диск для старта без задержек'),
                      ),
                      trailing: PolySettingsDropdown<NextTrackPrefetchMode>(
                        key: const ValueKey('storage_next_track_prefetch_dropdown'),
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
                        onChanged: (v) {
                          tick();
                          unawaited(
                            setNextTrackPrefetchMode(v).then(
                              (_) => _safeOnPrefetchPolicyChanged(),
                            ),
                          );
                        },
                      ),
                    ),
                  ),
                ],
                settingsDivider(cs),
                FutureBuilder<(int, double)>(
                  future: _cache,
                  builder: (context, snap) {
                    final (n, mb) = snap.data ?? (0, 0.0);
                    return ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                      tileColor: Colors.transparent,
                      leading: const SettingsIcon(Icons.cached_rounded),
                      title: Text(tr('Занято в кеше')),
                      subtitle: Text('$n · ${decimal(mb, 1)} ${tr('МБ')}'),
                      trailing: PolySettingsButton(
                        label: tr('Очистить'),
                        height: 31,
                        onPressed: () async {
                          if (!await showPolyConfirmDialog(
                            context,
                            title: tr('Очистить кеш?'),
                            message: tr('Сохранённые в кеше прослушанные треки будут удалены с устройства.'),
                          )) {
                            return;
                          }
                          tick();
                          try {
                            await clearCache();
                            _safeOnPrefetchPolicyChanged(invalidateCache: true);
                          } catch (_) {}
                          if (mounted && context.mounted) {
                            setState(() => _cache = cacheSize());
                            ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('Кеш очищен'))));
                          }
                        },
                      ),
                    );
                  },
                ),
                settingsDivider(cs),
                if (flow)
                  ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    tileColor: Colors.transparent,
                    leading: const SettingsIcon(Icons.storage_rounded),
                    title: Text(tr('Лимит кеша')),
                    subtitle: Text(tr('Старые треки удаляются при превышении лимита')),
                    trailing: PolySettingsDropdown<int>(
                      value: _cacheLimit,
                      minMenuWidth: 145,
                      options: [
                        PolyDropdownOption(value: 512, label: '512 ${tr('МБ')}'),
                        PolyDropdownOption(value: 1024, label: '1 ${tr('ГБ')}'),
                        PolyDropdownOption(value: 2048, label: '2 ${tr('ГБ')}'),
                        PolyDropdownOption(value: 4096, label: '4 ${tr('ГБ')}'),
                        const PolyDropdownOption(value: 0, label: '∞'),
                      ],
                      onChanged: (v) async {
                        tick();
                        await setSetting(key: 'cache_limit_mb', value: '$v');
                        await setCacheLimitMb(mb: BigInt.from(v));
                        if (mounted) {
                          setState(() {
                            _cacheLimit = v;
                            _cache = cacheSize();
                          });
                        }
                      },
                    ),
                  )
                else
                  _Choice(
                    icon: Icons.storage_rounded,
                    title: tr('Лимит кеша'),
                    subtitle: tr('Старые треки удаляются при превышении лимита'),
                    child: PillSwitch(
                      dense: true,
                      items: [
                        (null, '512 ${tr('МБ')}'),
                        (null, '1 ${tr('ГБ')}'),
                        (null, '2 ${tr('ГБ')}'),
                        (null, '4 ${tr('ГБ')}'),
                        (null, '∞'),
                      ],
                      selected: limitIdx < 0 ? 2 : limitIdx,
                      onChanged: (i) async {
                        tick();
                        final v = _limits[i];
                        await setSetting(key: 'cache_limit_mb', value: '$v');
                        await setCacheLimitMb(mb: BigInt.from(v));
                        if (mounted) {
                          setState(() {
                            _cacheLimit = v;
                            _cache = cacheSize();
                          });
                        }
                      },
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _MobileSearchItem {
  const _MobileSearchItem({
    required this.title,
    required this.subtitle,
    required this.tab,
    required this.tabLabel,
    required this.icon,
    required this.keywords,
    this.openThemeLibrary = false,
    this.openLegacyAppearance = false,
    this.openImport = false,
    this.focusUpdates = false,
  });

  final String title;
  final String subtitle;
  final int tab;
  final String tabLabel;
  final PolyIconKind icon;
  final String keywords;
  final bool openThemeLibrary;
  final bool openLegacyAppearance;
  final bool openImport;
  final bool focusUpdates;
}

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, this.focusUpdates = false});

  final bool focusUpdates;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  final ScrollController _scrollCtrl = ScrollController();
  final TextEditingController _searchCtrl = TextEditingController();
  final FocusNode _searchFocus = FocusNode();
  final GlobalKey _updateBannerKey = GlobalKey();
  final GlobalKey _aboutTileKey = GlobalKey();
  late Future<(int, double)> _downloads = downloadsSize();
  late Future<(int, double)> _cache = cacheSize();
  Future<Map<String, dynamic>?>? _update;
  String _version = '';
  bool _checking = false;
  bool _checkFailed = false;
  bool _searchOpen = false;
  String _searchQuery = '';
  int _tab = 0;

  Future<Map<String, dynamic>?> get update => _update ??= _checkUpdate();

  int _safeFadeSec() {
    try {
      return audio.fadeSec;
    } catch (_) {
      return 0;
    }
  }

  bool _safeNormLoudness() {
    try {
      return audio.normLoudness;
    } catch (_) {
      return true;
    }
  }

  String _safeSleepSubtitle() {
    try {
      return _sleepSubtitle();
    } catch (_) {
      return tr('Выключен');
    }
  }

  void _refreshUpdate({bool scrollAfter = false}) {
    tick();
    setState(() {
      _checking = true;
      _update = _checkUpdate().whenComplete(() {
        if (!mounted) return;
        setState(() => _checking = false);
        if (scrollAfter) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            _scrollToUpdates();
          });
        }
      });
    });
  }

  void _scrollToUpdates() {
    if (!mounted) return;
    final bannerCtx = _updateBannerKey.currentContext;
    if (bannerCtx != null) {
      Scrollable.ensureVisible(
        bannerCtx,
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOutCubic,
        alignment: 0.12,
      );
      return;
    }
    final aboutCtx = _aboutTileKey.currentContext;
    if (aboutCtx != null) {
      Scrollable.ensureVisible(
        aboutCtx,
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOutCubic,
        alignment: 0.4,
      );
      return;
    }
    if (_scrollCtrl.hasClients && _scrollCtrl.position.maxScrollExtent > 0) {
      _scrollCtrl.animateTo(
        _scrollCtrl.position.maxScrollExtent,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOutCubic,
      );
    }
  }

  @override
  void initState() {
    super.initState();
    if (widget.focusUpdates) _tab = 4;
    PackageInfo.fromPlatform().then((info) {
      if (mounted) {
        setState(() => _version = '${info.version} (${localAppBuild(info.buildNumber)})');
      }
    }).catchError((_) {});
    getSetting(key: 'stream_kbps').then((v) {
      if (mounted && (v == '160' || v == '128' || v == '64' || v == '0')) {
        setState(() => _streamKbps = v == '128' ? '160' : v!);
      }
    }).catchError((_) {});
    if (widget.focusUpdates) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (!kIsWeb) {
          _refreshUpdate(scrollAfter: true);
        }
        _scrollToUpdates();
      });
    }
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    _searchCtrl.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  Future<Map<String, dynamic>?> _checkUpdate() async {
    if (kIsWeb) return null;
    _checkFailed = false;
    final rel = await AppUpdater.instance.checkForUpdates(
      silent: true,
      allowBackgroundDownload: autoUpdateOn.value,
    );
    _checkFailed = AppUpdater.instance.checkFailed;
    return rel?.toLegacyAndroidMap();
  }

  void _openSearch() {
    tick();
    if (!_searchOpen) setState(() => _searchOpen = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _searchFocus.requestFocus();
    });
  }

  void _closeSearch() {
    if (!_searchOpen && _searchQuery.isEmpty) return;
    tick();
    _searchCtrl.clear();
    _searchFocus.unfocus();
    setState(() {
      _searchOpen = false;
      _searchQuery = '';
    });
  }

  void _applyFlowQuickPreset(String presetId) {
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
    setSetting(key: 'ui_theme_preset', value: p.id);
    setSetting(key: 'ui_accent', value: p.accentHex);
    syncAccentToProfileTheme(p.accentHex);
  }

  List<_MobileSearchItem> _buildSearchIndex() {
    final isLegacy = !isFlowSurfacePreset();
    return [
      _MobileSearchItem(
        title: tr('Библиотека тем'),
        subtitle: tr('9 тем оформления: Flow Matrix, Flow Paper и классика'),
        tab: 0,
        tabLabel: tr('Оформление'),
        icon: PolyIconKind.palette,
        keywords: 'тема темная светлая dark light oled бумага библиотека flow',
        openThemeLibrary: true,
      ),
      if (isLegacy)
        _MobileSearchItem(
          title: tr('Цвета и фон'),
          subtitle: tr('Акцентный цвет, градиент фона и сброс'),
          tab: 0,
          tabLabel: tr('Оформление'),
          icon: PolyIconKind.palette,
          keywords: 'цвет акцент градиент фон пипетка сбросить оформление',
          openLegacyAppearance: true,
        ),
      _MobileSearchItem(
        title: tr('Стиль прогресс-бара'),
        subtitle: tr('Полоса, Волна, Машинка, Уточка, Nyan, Космос'),
        tab: 0,
        tabLabel: tr('Оформление'),
        icon: PolyIconKind.pbLine,
        keywords: 'прогресс бар полоса волна машинка уточка nyan космос ползунок',
      ),
      _MobileSearchItem(
        title: tr('Новогодний снег'),
        subtitle: tr('Мягкий снегопад поверх интерфейса'),
        tab: 0,
        tabLabel: tr('Оформление'),
        icon: PolyIconKind.snow,
        keywords: 'снег новый год зима снежинки анимация',
      ),
      _MobileSearchItem(
        title: tr('Анимации и язык'),
        subtitle: tr('Плавность, пауза в фоне, язык интерфейса, вибрация'),
        tab: 0,
        tabLabel: tr('Оформление'),
        icon: PolyIconKind.globe,
        keywords:
            'язык language idioma langue sprache english русский español spanish português portuguese brasil portugal français french французский deutsch german немецкий анимация вибрация aod иконка',
      ),
      _MobileSearchItem(
        title: tr('Эквалайзер'),
        subtitle: tr('Частоты и пресеты звучания'),
        tab: 1,
        tabLabel: tr('Звук'),
        icon: PolyIconKind.eq,
        keywords: 'эквалайзер бас частоты eq звук аудио пресет',
      ),
      _MobileSearchItem(
        title: tr('Качество потока и переходы'),
        subtitle: tr('Битрейт, кроссфейд и выравнивание громкости'),
        tab: 1,
        tabLabel: tr('Звук'),
        icon: PolyIconKind.quality,
        keywords: 'качество битрейт 320 kbps кроссфейд переходы громкость звук',
      ),
      _MobileSearchItem(
        title: tr('Таймер сна'),
        subtitle: tr('Автоматическая пауза по времени или трекам'),
        tab: 1,
        tabLabel: tr('Звук'),
        icon: PolyIconKind.moon,
        keywords: 'таймер сон sleep выключение минуты пауза звук',
      ),
      _MobileSearchItem(
        title: tr('Настройка Моей волны'),
        subtitle: tr('Настроение, характер, фильтр длительности и огонёк'),
        tab: 2,
        tabLabel: tr('Волна'),
        icon: PolyIconKind.wave,
        keywords: 'моя волна настроение характер огонёк серия рекомендации',
      ),
      _MobileSearchItem(
        title: tr('Приватность и режим инкогнито'),
        subtitle: tr('Уведомления, видимость профиля и история'),
        tab: 3,
        tabLabel: tr('Приватность'),
        icon: PolyIconKind.shield,
        keywords: 'инкогнито приватность уведомления друзья профиль скрыть',
      ),
      _MobileSearchItem(
        title: tr('Память, кэш и загрузки'),
        subtitle: tr('Очистка кэша, лимит памяти и офлайн-треки'),
        tab: 4,
        tabLabel: tr('Система'),
        icon: PolyIconKind.database,
        keywords: 'память кэш кеш загрузки офлайн лимит очистить автоскачивание любимое плейлисты wifi предзагрузка prefetch',
      ),
      _MobileSearchItem(
        title: tr('Перенос медиатеки'),
        subtitle: tr('VK, Яндекс, Spotify, YouTube, SoundCloud'),
        tab: 4,
        tabLabel: tr('Система'),
        icon: PolyIconKind.importIcon,
        keywords: 'перенос импорт vk яндекс spotify youtube soundcloud плейлисты',
        openImport: true,
      ),
      _MobileSearchItem(
        title: tr('Обновления и поддержка'),
        subtitle: tr('Версия Poly Music, автообновление и обратная связь'),
        tab: 4,
        tabLabel: tr('Система'),
        icon: PolyIconKind.download,
        keywords: 'обновление версия обновить баг идея поддержка обратная связь',
        focusUpdates: true,
      ),
    ];
  }

  void _activateSearchItem(_MobileSearchItem item) {
    tick();
    _searchCtrl.clear();
    _searchFocus.unfocus();
    setState(() {
      _searchOpen = false;
      _searchQuery = '';
      _tab = item.tab;
    });
    if (item.openThemeLibrary) {
      Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const _MobileThemeLibraryPage()),
      );
    } else if (item.openLegacyAppearance) {
      Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const _LegacyAppearancePage()),
      );
    } else if (item.openImport) {
      openImport(context);
    } else if (item.focusUpdates) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToUpdates());
    }
  }

  Widget _highlightMatch(
    String text,
    String query, {
    required TextStyle baseStyle,
    required Color hlBg,
    required Color hlFg,
  }) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty) {
      return Text(text, style: baseStyle, maxLines: 2, overflow: TextOverflow.ellipsis);
    }
    final idx = text.toLowerCase().indexOf(q);
    if (idx < 0) {
      return Text(text, style: baseStyle, maxLines: 2, overflow: TextOverflow.ellipsis);
    }
    return Text.rich(
      TextSpan(
        style: baseStyle,
        children: [
          if (idx > 0) TextSpan(text: text.substring(0, idx)),
          TextSpan(
            text: text.substring(idx, idx + q.length),
            style: baseStyle.copyWith(
              color: hlFg,
              backgroundColor: hlBg,
              fontWeight: FontWeight.w700,
            ),
          ),
          if (idx + q.length < text.length) TextSpan(text: text.substring(idx + q.length)),
        ],
      ),
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
    );
  }

  Widget _buildHeaderUpdatePill(bool narrow) {
    if (kIsWeb) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: AppUpdater.instance,
      builder: (context, _) {
        final u = AppUpdater.instance;
        final rel = u.available;
        final busy = _checking ||
            u.stage == UpdateStage.checking ||
            u.stage == UpdateStage.downloading ||
            u.stage == UpdateStage.verifying ||
            u.stage == UpdateStage.installing;
        if (u.isReadyToRestart) {
          return PolySettingsButton(
            label: tr('Перезапустить'),
            primary: true,
            height: 32,
            onPressed: () => unawaited(u.relaunchUpdatedApp()),
          );
        }
        if (rel != null) {
          return PolySettingsButton(
            label: u.isReadyToInstall
                ? tr('Установить')
                : (narrow ? tr('Обновить') : '${tr('Обновить')} ${rel.versionName}'),
            primary: true,
            height: 32,
            onPressed: () {
              setState(() => _tab = 4);
              WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToUpdates());
            },
          );
        }
        return PolySettingsButton(
          label: busy
              ? tr('Проверка…')
              : (narrow ? tr('Обновления') : tr('Проверить')),
          height: 32,
          leading: busy
              ? const SizedBox(
                  width: 13,
                  height: 13,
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
          onPressed: busy ? null : () => _refreshUpdate(scrollAfter: false),
        );
      },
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
    final matches = _buildSearchIndex().where((it) {
      final hay = '${it.title} ${it.subtitle} ${it.tabLabel} ${it.keywords}'.toLowerCase();
      return tokens.every((tok) => hay.contains(tok));
    }).toList();

    if (matches.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 40),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              PolyMinimalIcon(PolyIconKind.search, size: 24, color: ink3),
              const SizedBox(height: 10),
              Text(
                tr('Ничего не нашлось'),
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: ink2),
              ),
              const SizedBox(height: 4),
              Text(
                tr('Попробуй другое слово — например «звук», «снег» или «кэш»'),
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12, color: ink3),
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
          InkWell(
            onTap: () => _activateSearchItem(matches[i]),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Row(
                children: [
                  SizedBox(
                    width: 24,
                    child: Center(
                      child: PolyMinimalIcon(matches[i].icon, size: 17, color: ink2),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        _highlightMatch(
                          matches[i].title,
                          q,
                          baseStyle: TextStyle(
                            fontSize: 13.8,
                            fontWeight: FontWeight.w600,
                            color: ink,
                          ),
                          hlBg: hlBg,
                          hlFg: ink,
                        ),
                        const SizedBox(height: 2),
                        _highlightMatch(
                          matches[i].subtitle,
                          q,
                          baseStyle: TextStyle(fontSize: 12, color: ink2),
                          hlBg: hlBg,
                          hlFg: ink,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: ink.withValues(alpha: isDark ? 0.06 : 0.05),
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: hairline, width: 1),
                    ),
                    child: Text(
                      matches[i].tabLabel,
                      style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w600, color: ink2),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildAccountRow(ColorScheme cs, bool isDark, Color ink, Color hairline) {
    return ValueListenableBuilder<Account?>(
      valueListenable: Api.instance.account,
      builder: (context, acc, _) {
        if (acc == null) return const SizedBox.shrink();
        final flow = isFlowSurfacePreset();
        return Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: DecoratedBox(
            decoration: flow
                ? BoxDecoration(
                    border: Border(
                      top: BorderSide(color: hairline, width: 1),
                      bottom: BorderSide(color: hairline, width: 1),
                    ),
                  )
                : const BoxDecoration(),
            child: Material(
              color: flow ? Colors.transparent : cs.surfaceContainer,
              borderRadius: flow ? BorderRadius.zero : BorderRadius.circular(24),
              clipBehavior: Clip.antiAlias,
              child: ListTile(
                tileColor: Colors.transparent,
                contentPadding: EdgeInsets.symmetric(
                  horizontal: flow ? 4 : 14,
                  vertical: 4,
                ),
                leading: AccountAvatar(account: acc, radius: 20),
                title: AccountName(
                  account: acc,
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 15,
                    color: flow ? ink : null,
                  ),
                ),
                subtitle: ValueListenableBuilder<DateTime?>(
                  valueListenable: lastSync,
                  builder: (context, dt, _) {
                    final handle = (acc.username != null && acc.username!.isNotEmpty)
                        ? '@${acc.username}'
                        : null;
                    String syncText;
                    if (dt != null) {
                      final h = dt.hour.toString().padLeft(2, '0');
                      final m = dt.minute.toString().padLeft(2, '0');
                      syncText = tr('Синхронизировано {t}').replaceAll('{t}', '$h:$m');
                    } else {
                      syncText = tr('Личный кабинет, синхронизация');
                    }
                    return Text(
                      handle != null ? '$handle · $syncText' : syncText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    );
                  },
                ),
                trailing: PolyMinimalIcon(
                  PolyIconKind.chevronRight,
                  size: 16,
                  color: cs.onSurfaceVariant,
                ),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const AccountPage()),
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildUpdateBanner(ColorScheme cs, bool isDark, Color ink, Color hairline) {
    return FutureBuilder<Map<String, dynamic>?>(
      future: update,
      initialData: kIsWeb ? null : AppUpdater.instance.available?.toLegacyAndroidMap(),
      builder: (context, snap) {
        final rel = snap.data;
        if (rel == null) return const SizedBox.shrink();
        final url = rel['url'] as String?;
        final flow = isFlowSurfacePreset();
        return Padding(
          key: _updateBannerKey,
          padding: const EdgeInsets.only(bottom: 14),
          child: Container(
            padding: const EdgeInsets.all(14),
            decoration: flow
                ? BoxDecoration(
                    color: ink.withValues(alpha: isDark ? 0.045 : 0.04),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: ink.withValues(alpha: 0.16), width: 1),
                  )
                : BoxDecoration(
                    color: cs.tertiaryContainer,
                    borderRadius: BorderRadius.circular(24),
                  ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.system_update_rounded,
                      size: 19,
                      color: flow ? ink : cs.onTertiaryContainer,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        tr('Доступно обновление {v}')
                            .replaceAll('{v}', rel['version_name'] as String? ?? ''),
                        style: TextStyle(
                          color: flow ? ink : cs.onTertiaryContainer,
                          fontWeight: FontWeight.w700,
                          fontSize: 14,
                        ),
                      ),
                    ),
                  ],
                ),
                if (rel['notes'] != null && (rel['notes'] as String).trim().isNotEmpty) ...[
                  const SizedBox(height: 6),
                  ExpandableReleaseNotes(
                    notes: rel['notes'] as String,
                    collapsedMaxLines: 3,
                    style: TextStyle(
                      fontSize: 12.4,
                      height: 1.4,
                      color: flow
                          ? ink.withValues(alpha: 0.68)
                          : cs.onTertiaryContainer,
                    ),
                    toggleColor: flow ? ink : cs.onTertiaryContainer,
                    onOpenHistory: () =>
                        showChangelogSheet(context, currentVersion: _version),
                  ),
                ],
                const SizedBox(height: 10),
                if (url != null) UpdateButton(release: rel),
              ],
            ),
          ),
        );
      },
    );
  }

  List<Widget> _buildAppearanceTab(
    ColorScheme cs,
    bool isDark,
    Color ink,
    Color ink2,
    Color ink3,
    Color hairline,
  ) {
    return [
      _buildAccountRow(cs, isDark, ink, hairline),
      _buildUpdateBanner(cs, isDark, ink, hairline),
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
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              tick();
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const _MobileThemeLibraryPage(),
                ),
              );
            },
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
        ],
      ),
      const SizedBox(height: 10),
      PolyQuickThemeRow(
        onSelectDark: () => _applyFlowQuickPreset(flowDarkPresetId),
        onSelectLight: () => _applyFlowQuickPreset(flowLightPresetId),
      ),
      const SizedBox(height: 12),
      MobileThemePresetLauncher(
        onTap: () {
          tick();
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => const _MobileThemeLibraryPage(),
            ),
          );
        },
      ),
      ValueListenableBuilder<String>(
        valueListenable: themePreset,
        builder: (context, _, _) {
          if (isFlowSurfacePreset()) return const SizedBox.shrink();
          return Column(
            children: [
              ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                tileColor: Colors.transparent,
                leading: const SettingsIcon(Icons.palette_outlined),
                title: Text(tr('Оформление темы')),
                subtitle: Text(tr('Цветокор, фон приложения и сброс')),
                trailing: PolySettingsButton(
                  label: '${tr('Настроить')} →',
                  height: 31,
                  onPressed: () {
                    tick();
                    Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const _LegacyAppearancePage(),
                      ),
                    );
                  },
                ),
                onTap: () {
                  tick();
                  Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => const _LegacyAppearancePage(),
                    ),
                  );
                },
              ),
              settingsDivider(cs),
            ],
          );
        },
      ),
      ValueListenableBuilder<ProgressBarCompanion>(
        valueListenable: progressBarCompanion,
        builder: (context, companion, _) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              tileColor: Colors.transparent,
              leading: const SettingsIcon(Icons.linear_scale_rounded),
              title: Text(tr('Стиль прогресс-бара')),
              subtitle: Text(tr('Внешний вид полосы воспроизведения')),
              trailing: PolySettingsDropdown<ProgressBarCompanion>(
                value: companion,
                minMenuWidth: 196,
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
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
              child: PolyProgressBarPreviewStrip(style: companion),
            ),
          ],
        ),
      ),
      settingsDivider(cs),
      ValueListenableBuilder<bool>(
        valueListenable: snowEnabled,
        builder: (context, on, _) => ListTile(
          key: const Key('ny_snow_settings_card'),
          contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          tileColor: Colors.transparent,
          leading: const SettingsIcon(Icons.ac_unit_rounded),
          title: Text(tr('Новогодний снег')),
          subtitle: Text(tr('Мягкий снегопад поверх интерфейса')),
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
      settingsDivider(cs),
      ValueListenableBuilder<bool>(
        valueListenable: hapticsOn,
        builder: (context, on, _) => ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          tileColor: Colors.transparent,
          leading: const SettingsIcon(Icons.vibration_rounded),
          title: Text(tr('Вибрация при нажатиях')),
          subtitle: Text(tr('Лёгкий отклик кнопок')),
          trailing: PolySettingsSwitch(
            value: on,
            onChanged: (v) {
              hapticsOn.value = v;
              if (v) HapticFeedback.selectionClick();
              setSetting(key: 'ui_haptics', value: v ? '1' : '0');
            },
          ),
        ),
      ),
      settingsDivider(cs),
      ValueListenableBuilder<AnimationQuality>(
        valueListenable: animQuality,
        builder: (context, q, _) => ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          tileColor: Colors.transparent,
          leading: const SettingsIcon(Icons.motion_photos_on_rounded),
          title: Text(tr('Анимации интерфейса')),
          subtitle: Text(tr('Плавность переходов и фоновой волны')),
          trailing: PolySettingsDropdown<AnimationQuality>(
            value: q,
            minMenuWidth: 155,
            options: [
              PolyDropdownOption(value: AnimationQuality.smooth, label: tr('Все')),
              PolyDropdownOption(value: AnimationQuality.reduced, label: tr('Минимум')),
              PolyDropdownOption(value: AnimationQuality.off, label: tr('Выкл')),
            ],
            onChanged: (v) {
              tick();
              unawaited(setAnimQuality(v));
            },
          ),
        ),
      ),
      settingsDivider(cs),
      ValueListenableBuilder<AnimPausePolicy>(
        valueListenable: animPausePolicy,
        builder: (context, policy, _) => ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          tileColor: Colors.transparent,
          leading: const SettingsIcon(Icons.energy_savings_leaf_rounded),
          title: Text(tr('Пауза анимаций')),
          subtitle: Text(tr('Экономия батареи в фоне')),
          trailing: PolySettingsDropdown<AnimPausePolicy>(
            value: policy,
            minMenuWidth: 165,
            options: [
              PolyDropdownOption(value: AnimPausePolicy.unfocused, label: tr('В фоне')),
              PolyDropdownOption(value: AnimPausePolicy.minimized, label: tr('Свёрнуто')),
              PolyDropdownOption(value: AnimPausePolicy.never, label: tr('Всегда')),
            ],
            onChanged: (v) {
              tick();
              unawaited(setAnimPausePolicy(v));
            },
          ),
        ),
      ),
      settingsDivider(cs),
      ValueListenableBuilder<String>(
        valueListenable: appLang,
        builder: (context, lang, _) => ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          tileColor: Colors.transparent,
          leading: const SettingsIcon(Icons.translate_rounded),
          title: Text(
            tr('Язык / Language'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            tr('Язык интерфейса приложения'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: PolySettingsDropdown<String>(
            key: const ValueKey('mobile_settings_lang_dropdown'),
            value: normalizeLang(lang),
            minMenuWidth: 230,
            options: [
              for (final opt in kSupportedLanguages)
                PolyDropdownOption<String>(
                  value: opt.code,
                  label: opt.nativeLabel,
                  subtitle: opt.shortBadge,
                ),
            ],
            onChanged: (code) {
              tick();
              setLang(code);
            },
          ),
        ),
      ),
      if (!kIsWeb) ...[
        settingsDivider(cs),
        ValueListenableBuilder<AodConfig>(
          valueListenable: AodService.instance.config,
          builder: (context, aodCfg, _) => ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            tileColor: Colors.transparent,
            leading: const SettingsIcon(Icons.aod_rounded),
            title: const Text('Always-On Display (AOD)'),
            subtitle: Text(
              '${aodModeLabel(aodCfg.mode)} · ${aodCfg.autoScreenOff ? tr('Авто при блокировке') : tr('Глаз Poly, плеер и умные пиксели')}',
            ),
            trailing: PolyMinimalIcon(
              PolyIconKind.chevronRight,
              size: 16,
              color: cs.onSurfaceVariant,
            ),
            onTap: () {
              tick();
              Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const AodStudioPage()),
              );
            },
          ),
        ),
      ],
      settingsDivider(cs),
      ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
        tileColor: Colors.transparent,
        leading: const SettingsIcon(Icons.apps_rounded),
        title: Text(tr('Иконка и оформление')),
        subtitle: Text(tr('Иконка на главном экране и тема профиля')),
        trailing: PolyMinimalIcon(
          PolyIconKind.chevronRight,
          size: 16,
          color: cs.onSurfaceVariant,
        ),
        onTap: () {
          tick();
          Navigator.of(context).push(
            MaterialPageRoute<void>(builder: (_) => const ThemeSettingsPage()),
          );
        },
      ),
    ];
  }

  List<Widget> _buildSoundTab(ColorScheme cs) {
    final fadeSec = _safeFadeSec();
    final normLoud = _safeNormLoudness();
    return [
      SettingsGroup(
        title: tr('Звук и воспроизведение'),
        rows: [
          if (!kIsWeb) ...[
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              tileColor: Colors.transparent,
              leading: const SettingsIcon(Icons.equalizer_rounded),
              title: Text(tr('Эквалайзер')),
              subtitle: Text(tr('Частоты и пресеты звучания')),
              trailing: PolySettingsButton(
                label: tr('Открыть'),
                primary: true,
                height: 31,
                onPressed: () {
                  tick();
                  equalizerSheet(context);
                },
              ),
              onTap: () {
                tick();
                equalizerSheet(context);
              },
            ),
            settingsDivider(cs),
          ],
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            tileColor: Colors.transparent,
            leading: const SettingsIcon(Icons.high_quality_rounded),
            title: Text(tr('Качество потока')),
            subtitle: Text(tr('Автоматически подбирает оптимальный битрейт')),
            trailing: PolySettingsDropdown<String>(
              value: _streamKbps,
              minMenuWidth: 190,
              options: [
                PolyDropdownOption(value: '0', label: tr('Высокое'), subtitle: tr('Макс. качество')),
                PolyDropdownOption(value: '160', label: tr('Обычное'), subtitle: '128–160 kbps'),
                PolyDropdownOption(value: '64', label: tr('Экономия'), subtitle: tr('Мин. трафик')),
              ],
              onChanged: (v) {
                tick();
                setState(() => _streamKbps = v);
                setSetting(key: 'stream_kbps', value: v);
                setStreamQuality(maxKbps: int.parse(v));
                _safeOnPrefetchPolicyChanged(invalidateCache: true);
              },
            ),
          ),
          settingsDivider(cs),
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            tileColor: Colors.transparent,
            leading: const SettingsIcon(Icons.graphic_eq_rounded),
            title: Text(tr('Плавные переходы')),
            subtitle: Text(tr('Кроссфейд при переключении треков')),
            trailing: PolySettingsDropdown<int>(
              value: const [0, 3, 6].contains(fadeSec) ? fadeSec : 0,
              minMenuWidth: 140,
              options: [
                PolyDropdownOption(value: 0, label: tr('Выкл')),
                PolyDropdownOption(value: 3, label: tr('3 с')),
                PolyDropdownOption(value: 6, label: tr('6 с')),
              ],
              onChanged: (sec) {
                tick();
                try {
                  audio.fadeSec = sec;
                } catch (_) {}
                setSetting(key: 'audio_fade', value: '$sec');
                setState(() {});
              },
            ),
          ),
          if (!kIsWeb) ...[
            settingsDivider(cs),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              tileColor: Colors.transparent,
              leading: const SettingsIcon(Icons.volume_up_rounded),
              title: Text(tr('Выравнивание громкости')),
              subtitle: Text(tr('Одинаковый уровень громкости между треками')),
              trailing: PolySettingsSwitch(
                value: normLoud,
                onChanged: (v) async {
                  tick();
                  try {
                    await audio.setLoudnessNorm(v);
                  } catch (_) {}
                  if (mounted) setState(() {});
                },
              ),
            ),
          ],
          settingsDivider(cs),
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            tileColor: Colors.transparent,
            leading: const SettingsIcon(Icons.bedtime_rounded),
            title: Text(tr('Таймер сна')),
            subtitle: Text(_safeSleepSubtitle()),
            trailing: PolySettingsButton(
              label: tr('Настроить'),
              height: 31,
              onPressed: () async {
                tick();
                await sleepTimerSheet(context);
                if (mounted) setState(() {});
              },
            ),
            onTap: () async {
              tick();
              await sleepTimerSheet(context);
              if (mounted) setState(() {});
            },
          ),
        ],
      ),
    ];
  }

  List<Widget> _buildWaveTab(ColorScheme cs) {
    return [
      SettingsGroup(
        title: tr('Моя волна'),
        rows: [
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            tileColor: Colors.transparent,
            leading: const SettingsIcon(Icons.waves_rounded),
            title: Text(tr('Настройка Моей волны')),
            subtitle: Text(tr('Настроение, характер и скрытые артисты')),
            trailing: PolySettingsButton(
              label: tr('Открыть'),
              primary: true,
              height: 31,
              onPressed: () async {
                tick();
                await showWaveSheet(context);
                if (mounted) setState(() {});
              },
            ),
            onTap: () async {
              tick();
              await showWaveSheet(context);
              if (mounted) setState(() {});
            },
          ),
          settingsDivider(cs),
          ValueListenableBuilder<int>(
            valueListenable: waveMood,
            builder: (context, mood, _) => ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              tileColor: Colors.transparent,
              leading: const SettingsIcon(Icons.mood_rounded),
              title: Text(tr('Настроение волны')),
              subtitle: Text(tr('Эмоциональный вектор потока')),
              trailing: PolySettingsDropdown<int>(
                value: mood,
                minMenuWidth: 165,
                options: [
                  PolyDropdownOption(value: 0, label: tr('Любое')),
                  PolyDropdownOption(value: 2, label: tr('Бодрое')),
                  PolyDropdownOption(value: 3, label: tr('Спокойное')),
                  PolyDropdownOption(value: 1, label: tr('Грустное')),
                  PolyDropdownOption(value: 4, label: tr('Мрачное')),
                ],
                onChanged: (id) {
                  tick();
                  unawaited(
                    setWaveMood(id).then((_) => audio.rebuildWaveQueue(() => smartWave())),
                  );
                },
              ),
            ),
          ),
          settingsDivider(cs),
          ValueListenableBuilder<bool>(
            valueListenable: waveDurationFilter,
            builder: (context, on, _) => ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              tileColor: Colors.transparent,
              leading: const SettingsIcon(Icons.schedule_rounded),
              title: Text(tr('Фильтр длительности')),
              subtitle: Text(tr('Отсеивать слишком короткие и очень длинные треки')),
              trailing: PolySettingsSwitch(
                value: on,
                onChanged: (v) {
                  tick();
                  unawaited(
                    setWaveDurationFilter(v).then((_) => audio.rebuildWaveQueue(() => smartWave())),
                  );
                },
              ),
            ),
          ),
          settingsDivider(cs),
          ValueListenableBuilder<bool>(
            valueListenable: waveShowStreak,
            builder: (context, on, _) => ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              tileColor: Colors.transparent,
              leading: const SizedBox(
                width: 24,
                height: 24,
                child: Center(child: StreakFireIcon(size: 18)),
              ),
              title: Text(tr('Огонёк треков подряд')),
              subtitle: Text(tr('Показывать серию рядом с «Моей волной»')),
              trailing: PolySettingsSwitch(
                value: on,
                onChanged: (v) {
                  tick();
                  setWaveShowStreak(v);
                },
              ),
            ),
          ),
        ],
      ),
      SettingsGroup(
        title: tr('Радио по треку'),
        rows: [
          ValueListenableBuilder<int>(
            valueListenable: trackRadioDiscoveryMode,
            builder: (context, mode, _) => ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              tileColor: Colors.transparent,
              leading: const SettingsIcon(Icons.explore_rounded),
              title: Text(tr('Уровень открытий')),
              subtitle: Text(
                tr('Баланс между похожими хитами и малоизвестными артистами'),
              ),
              trailing: PolySettingsDropdown<int>(
                value: mode,
                minMenuWidth: 185,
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
                onChanged: (v) {
                  tick();
                  unawaited(setTrackRadioDiscoveryMode(v));
                },
              ),
            ),
          ),
          settingsDivider(cs),
          ValueListenableBuilder<bool>(
            valueListenable: trackRadioFilterVariants,
            builder: (context, on, _) => ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              tileColor: Colors.transparent,
              leading: const SettingsIcon(Icons.tune_rounded),
              title: Text(tr('Фильтр ремиксов и вариаций')),
              subtitle: Text(
                tr('Скрывать ремиксы, slowed, sped up, live и каверы'),
              ),
              trailing: PolySettingsSwitch(
                value: on,
                onChanged: (v) {
                  tick();
                  unawaited(setTrackRadioFilterVariants(v));
                },
              ),
            ),
          ),
          settingsDivider(cs),
          ValueListenableBuilder<bool>(
            valueListenable: trackRadioLiveAdapt,
            builder: (context, on, _) => ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              tileColor: Colors.transparent,
              leading: const SettingsIcon(Icons.auto_awesome_rounded),
              title: Text(tr('Адаптация к пропускам и лайкам')),
              subtitle: Text(
                tr('Убирать пропущенных артистов и усиливать понравившиеся треки'),
              ),
              trailing: PolySettingsSwitch(
                value: on,
                onChanged: (v) {
                  tick();
                  unawaited(setTrackRadioLiveAdapt(v));
                },
              ),
            ),
          ),
          settingsDivider(cs),
          ValueListenableBuilder<bool>(
            valueListenable: trackRadioSeamless,
            builder: (context, on, _) => ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              tileColor: Colors.transparent,
              leading: const SettingsIcon(Icons.playlist_play_rounded),
              title: Text(tr('Не перезапускать текущий трек')),
              subtitle: Text(
                tr('Подменять только следующую очередь без обрыва воспроизведения'),
              ),
              trailing: PolySettingsSwitch(
                value: on,
                onChanged: (v) {
                  tick();
                  unawaited(setTrackRadioSeamless(v));
                },
              ),
            ),
          ),
        ],
      ),
    ];
  }

  List<Widget> _buildPrivacyTab(ColorScheme cs) {
    return [
      SettingsGroup(
        title: tr('Общение и приватность'),
        rows: [
          ValueListenableBuilder<bool>(
            valueListenable: incognitoOn,
            builder: (context, on, _) => ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              tileColor: Colors.transparent,
              leading: const SettingsIcon(Icons.visibility_off_rounded),
              title: Text(tr('Режим инкогнито')),
              subtitle: Text(tr('Не записывать прослушивания, статистику и историю поиска')),
              trailing: PolySettingsSwitch(
                value: on,
                onChanged: (v) {
                  tick();
                  incognitoOn.value = v;
                  setSetting(key: 'incognito', value: v ? '1' : '0');
                },
              ),
            ),
          ),
          settingsDivider(cs),
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            tileColor: Colors.transparent,
            leading: const SettingsIcon(Icons.shield_rounded),
            title: Text(tr('Приватность профиля')),
            subtitle: Text(tr('Статус, статистика, витрина, плейлисты, друзья, комментарии')),
            trailing: PolySettingsButton(
              label: tr('Настроить'),
              height: 31,
              onPressed: () {
                tick();
                openPrivacySettings(context);
              },
            ),
            onTap: () {
              tick();
              openPrivacySettings(context);
            },
          ),
          settingsDivider(cs),
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            tileColor: Colors.transparent,
            leading: const SettingsIcon(Icons.notifications_rounded),
            title: Text(tr('Уведомления')),
            subtitle: Text(tr('Друзья, комментарии, лайки, обновления')),
            trailing: PolySettingsButton(
              label: tr('Открыть'),
              height: 31,
              onPressed: () {
                tick();
                Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const NotificationSettingsPage()),
                );
              },
            ),
            onTap: () {
              tick();
              Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const NotificationSettingsPage()),
              );
            },
          ),
        ],
      ),
      const FeedbackSettingsCard(),
    ];
  }

  List<Widget> _buildSystemTab(
    ColorScheme cs,
    bool isDark,
    Color ink,
    Color hairline,
  ) {
    return [
      _buildUpdateBanner(cs, isDark, ink, hairline),
      SettingsGroup(
        title: tr('Память и данные'),
        rows: [
          FutureBuilder<(int, double)>(
            future: _cache,
            builder: (context, cSnap) => FutureBuilder<(int, double)>(
              future: _downloads,
              builder: (context, dSnap) {
                final cMb = decimal((cSnap.data ?? (0, 0.0)).$2, 0);
                final dMb = decimal((dSnap.data ?? (0, 0.0)).$2, 0);
                return ListTile(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                  tileColor: Colors.transparent,
                  leading: const SettingsIcon(Icons.folder_rounded),
                  title: Text(tr('Память и загрузки')),
                  subtitle: Text(
                    tr('Кеш {c} МБ · Загрузки {d} МБ')
                        .replaceAll('{c}', cMb)
                        .replaceAll('{d}', dMb),
                  ),
                  trailing: PolyMinimalIcon(
                    PolyIconKind.chevronRight,
                    size: 16,
                    color: cs.onSurfaceVariant,
                  ),
                  onTap: () async {
                    tick();
                    await Navigator.of(context).push(
                      MaterialPageRoute<void>(builder: (_) => const StorageSettingsPage()),
                    );
                    if (mounted) {
                      setState(() {
                        _cache = cacheSize();
                        _downloads = downloadsSize();
                      });
                    }
                  },
                );
              },
            ),
          ),
          settingsDivider(cs),
          if (!kIsWeb)
            const _SettingsAutoDownloadSection(
              keyPrefix: 'settings_sys',
            ),
          ValueListenableBuilder<bool>(
            valueListenable: cacheOn,
            builder: (context, on, _) => ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              tileColor: Colors.transparent,
              leading: const SettingsIcon(Icons.save_alt_rounded),
              title: Text(tr('Кешировать прослушанное')),
              subtitle: Text(tr('Мгновенный старт треков и экономия трафика')),
              trailing: PolySettingsSwitch(
                value: on,
                onChanged: (v) {
                  tick();
                  cacheOn.value = v;
                  setCacheEnabled(on_: v);
                  setSetting(key: 'cache_enabled', value: v ? '1' : '0');
                  _safeOnPrefetchPolicyChanged(invalidateCache: !v);
                },
              ),
            ),
          ),
          if (!kIsWeb) ...[
            settingsDivider(cs),
            ValueListenableBuilder<NextTrackPrefetchMode>(
              valueListenable: nextTrackPrefetchMode,
              builder: (context, mode, _) => ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                tileColor: Colors.transparent,
                leading: const SettingsIcon(Icons.bolt_rounded),
                title: Text(tr('Предзагрузка следующего трека')),
                subtitle: Text(
                  tr('Кэширует следующий трек на диск для старта без задержек'),
                ),
                trailing: PolySettingsDropdown<NextTrackPrefetchMode>(
                  key: const ValueKey('settings_next_track_prefetch_dropdown'),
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
                  onChanged: (v) {
                    tick();
                    unawaited(
                      setNextTrackPrefetchMode(v).then(
                        (_) => _safeOnPrefetchPolicyChanged(),
                      ),
                    );
                  },
                ),
              ),
            ),
          ],
          settingsDivider(cs),
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            tileColor: Colors.transparent,
            leading: const SettingsIcon(Icons.move_down_rounded),
            title: Text(tr('Перенос медиатеки')),
            subtitle: Text(tr('VK, Яндекс, Spotify, YouTube, SoundCloud')),
            trailing: PolySettingsButton(
              label: tr('Импорт'),
              primary: true,
              height: 31,
              onPressed: () {
                tick();
                openImport(context);
              },
            ),
            onTap: () {
              tick();
              openImport(context);
            },
          ),
        ],
      ),
      SettingsGroup(
        title: tr('О приложении'),
        rows: [
          FutureBuilder<Map<String, dynamic>?>(
            future: update,
            initialData: kIsWeb ? null : AppUpdater.instance.available?.toLegacyAndroidMap(),
            builder: (context, snap) {
              final rel = snap.data;
              final status = _checking
                  ? tr('Проверяю обновления…')
                  : _checkFailed
                      ? tr('Нет связи с сервером')
                      : rel != null
                          ? tr('Доступно обновление {v}')
                              .replaceAll('{v}', rel['version_name'] as String? ?? '')
                          : tr('Актуальная версия');
              final sub = _version.isEmpty ? status : '$_version · $status';
              return ListTile(
                key: _aboutTileKey,
                contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                tileColor: Colors.transparent,
                leading: const SettingsIcon(Icons.info_outline_rounded),
                title: const Text('Poly Music'),
                subtitle: Text(sub),
                trailing: kIsWeb
                    ? null
                    : _checking
                        ? const SizedBox(
                            width: 20,
                            height: 20,
                            child: PolyLiquidLoader(strokeWidth: 2),
                          )
                        : PolySettingsButton(
                            label: tr('Проверить'),
                            height: 31,
                            onPressed: _refreshUpdate,
                          ),
              );
            },
          ),
          if (!kIsWeb) ...[
            settingsDivider(cs),
            ValueListenableBuilder<bool>(
              valueListenable: autoUpdateOn,
              builder: (context, on, _) => ListTile(
                contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                tileColor: Colors.transparent,
                leading: const SettingsIcon(Icons.autorenew_rounded),
                title: Text(tr('Автообновление в фоне')),
                subtitle: Text(tr('Скачивает обновления автоматически в фоне')),
                trailing: PolySettingsSwitch(
                  value: on,
                  onChanged: (v) {
                    tick();
                    unawaited(setAutoUpdateEnabled(v));
                  },
                ),
              ),
            ),
          ],
          settingsDivider(cs),
          ListTile(
            contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            tileColor: Colors.transparent,
            leading: const SettingsIcon(Icons.article_outlined),
            title: Text(tr('История обновлений')),
            subtitle: Text(tr('Список исправлений и новых функций по версиям')),
            trailing: PolyMinimalIcon(
              PolyIconKind.chevronRight,
              size: 16,
              color: cs.onSurfaceVariant,
            ),
            onTap: () {
              tick();
              unawaited(showChangelogSheet(context, currentVersion: _version));
            },
          ),
          if (canOpenYearReview()) ...[
            settingsDivider(cs),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              tileColor: Colors.transparent,
              leading: const SettingsIcon(Icons.auto_awesome_rounded),
              title: Text(tr('Итоги года 2026')),
              subtitle: Text(
                isYearReviewWindowOpen()
                    ? tr('Твои любимые треки, артисты и карточка 2026 года')
                    : tr('Предпросмотр итогов года (откроется всем 31 декабря)'),
              ),
              trailing: PolyMinimalIcon(
                PolyIconKind.chevronRight,
                size: 16,
                color: cs.onSurfaceVariant,
              ),
              onTap: () => openYearReview(context),
            ),
          ],
          if (startupReport.isNotEmpty && Api.instance.account.value?.tester == true) ...[
            settingsDivider(cs),
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              tileColor: Colors.transparent,
              leading: const SettingsIcon(Icons.timer_outlined),
              title: Text(tr('Запуск, мс')),
              subtitle: Text(startupReport),
              onLongPress: () => Clipboard.setData(ClipboardData(text: startupReport)),
            ),
          ],
        ],
      ),
      const FeedbackSettingsCard(),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final flow = isFlowSurfacePreset();
    final bg = flow ? (isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE)) : cs.surface;
    final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.58);
    final ink3 = ink.withValues(alpha: isDark ? 0.36 : 0.42);
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.11);
    final mq = MediaQuery.of(context);
    final narrow = mq.size.width < 380 || mq.textScaler.scale(1.0) > 1.1;
    final canPop = Navigator.of(context).canPop();

    final tabs = [
      (label: tr('Оформление'), icon: PolyIconKind.palette),
      (label: tr('Звук'), icon: PolyIconKind.volume),
      (label: tr('Волна'), icon: PolyIconKind.wave),
      (label: tr('Приватность'), icon: PolyIconKind.shield),
      (label: tr('Система'), icon: PolyIconKind.database),
    ];

    final list = ValueListenableBuilder<String>(
      valueListenable: appLang,
      builder: (context, _, _) => ListTileTheme(
        data: const ListTileThemeData(
          contentPadding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          horizontalTitleGap: 12,
          minLeadingWidth: 22,
        ),
        child: ListView(
          controller: _scrollCtrl,
          padding: EdgeInsets.fromLTRB(narrow ? 12 : 18, 12, narrow ? 12 : 18, 40),
          children: [
            // Flow Surface Header: Back (if pushed) + Version/Title + 32x32 Search Loupe + Update Pill
            Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                if (canPop) ...[
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2, right: 10),
                    child: Material(
                      color: ink.withValues(alpha: isDark ? 0.055 : 0.045),
                      shape: CircleBorder(
                        side: BorderSide(color: ink.withValues(alpha: 0.12), width: 1),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: InkWell(
                        customBorder: const CircleBorder(),
                        onTap: () {
                          tick();
                          Navigator.of(context).maybePop();
                        },
                        child: SizedBox.square(
                          dimension: 32,
                          child: Center(
                            child: Icon(
                              Icons.arrow_back_rounded,
                              size: 16,
                              color: ink.withValues(alpha: 0.86),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        (_version.isEmpty ? 'POLY MUSIC' : 'POLY MUSIC $_version').toUpperCase(),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 9.5,
                          fontWeight: FontWeight.w600,
                          letterSpacing: 1.35,
                          color: ink3,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        tr('Настройки'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: narrow ? 23 : 26,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.6,
                          color: ink,
                          height: 1.1,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Material(
                  color: _searchOpen
                      ? ink.withValues(alpha: isDark ? 0.14 : 0.10)
                      : ink.withValues(alpha: isDark ? 0.055 : 0.045),
                  shape: CircleBorder(
                    side: BorderSide(
                      color: ink.withValues(alpha: _searchOpen ? 0.28 : 0.12),
                      width: 1,
                    ),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    key: const ValueKey('mobile_settings_search_btn'),
                    customBorder: const CircleBorder(),
                    onTap: _searchOpen ? _closeSearch : _openSearch,
                    child: SizedBox.square(
                      dimension: 32,
                      child: Center(
                        child: PolyMinimalIcon(
                          PolyIconKind.search,
                          size: 15,
                          color: ink.withValues(alpha: _searchOpen ? 0.96 : 0.78),
                        ),
                      ),
                    ),
                  ),
                ),
                if (!kIsWeb) ...[
                  const SizedBox(width: 7),
                  _buildHeaderUpdatePill(narrow),
                ],
              ],
            ),

            // Expandable inline live search bar across all 5 tabs
            AnimatedSize(
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              alignment: Alignment.topCenter,
              child: !_searchOpen
                  ? const SizedBox.shrink()
                  : Padding(
                      padding: const EdgeInsets.only(top: 12),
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
                            PolyMinimalIcon(PolyIconKind.search, size: 15, color: ink2),
                            const SizedBox(width: 10),
                            Expanded(
                              child: TextField(
                                controller: _searchCtrl,
                                focusNode: _searchFocus,
                                onChanged: (v) => setState(() => _searchQuery = v),
                                style: TextStyle(fontSize: 13.4, color: ink),
                                decoration: InputDecoration(
                                  isDense: true,
                                  border: InputBorder.none,
                                  contentPadding: EdgeInsets.zero,
                                  hintText: tr('Поиск по настройкам…'),
                                  hintStyle: TextStyle(fontSize: 13.4, color: ink3),
                                ),
                              ),
                            ),
                            GestureDetector(
                              onTap: _closeSearch,
                              child: Container(
                                width: 24,
                                height: 24,
                                decoration: BoxDecoration(
                                  color: ink.withValues(alpha: 0.08),
                                  shape: BoxShape.circle,
                                ),
                                alignment: Alignment.center,
                                child: Icon(Icons.close_rounded, size: 14, color: ink2),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
            ),

            const SizedBox(height: 16),

            if (_searchQuery.trim().isNotEmpty)
              _buildSearchResults(
                isDark: isDark,
                ink: ink,
                ink2: ink2,
                ink3: ink3,
                hairline: hairline,
              )
            else ...[
              // Clean 2px-underline tab bar (5 tabs in priority order)
              Container(
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: hairline, width: 1)),
                ),
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      for (var i = 0; i < tabs.length; i++) ...[
                        if (i > 0) const SizedBox(width: 18),
                        GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: () {
                            if (_tab == i) return;
                            tick();
                            setState(() => _tab = i);
                          },
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 160),
                            padding: const EdgeInsets.only(bottom: 10),
                            decoration: BoxDecoration(
                              border: Border(
                                bottom: BorderSide(
                                  color: _tab == i ? ink : Colors.transparent,
                                  width: 2,
                                ),
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                PolyMinimalIcon(
                                  tabs[i].icon,
                                  size: 14.5,
                                  color: _tab == i ? ink : ink2,
                                  active: _tab == i,
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  tabs[i].label,
                                  style: TextStyle(
                                    fontSize: 12.8,
                                    fontWeight: _tab == i ? FontWeight.w700 : FontWeight.w500,
                                    color: _tab == i ? ink : ink2,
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
              const SizedBox(height: 14),
              ...switch (_tab) {
                0 => _buildAppearanceTab(cs, isDark, ink, ink2, ink3, hairline),
                1 => _buildSoundTab(cs),
                2 => _buildWaveTab(cs),
                3 => _buildPrivacyTab(cs),
                _ => _buildSystemTab(cs, isDark, ink, hairline),
              },
            ],
          ],
        ),
      ),
    );

    return Scaffold(
      backgroundColor: bg,
      body: SafeArea(
        bottom: false,
        child: _constrainSettingsBody(context, list),
      ),
    );
  }
}

/// Shared Settings section for Auto-Download controls (Favorites, Playlists +
/// per-playlist picker sub-row, and mobile-only Wi-Fi toggle).
class _SettingsAutoDownloadSection extends StatefulWidget {
  const _SettingsAutoDownloadSection({required this.keyPrefix});

  final String keyPrefix;

  @override
  State<_SettingsAutoDownloadSection> createState() =>
      _SettingsAutoDownloadSectionState();
}

class _SettingsAutoDownloadSectionState
    extends State<_SettingsAutoDownloadSection> {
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
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final isFlow = isFlowSurfacePreset();
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final mgr = OfflineManager.instance;
    final p = widget.keyPrefix;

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
            ListTile(
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              tileColor: Colors.transparent,
              leading: const SettingsIcon(Icons.favorite_border_rounded),
              title: Text(tr('Автоскачивание Любимого')),
              subtitle: Text(
                tr('Скачивать треки при добавлении в Любимое'),
              ),
              trailing: PolySettingsSwitch(
                key: ValueKey('${p}_auto_fav_switch'),
                value: favOn,
                onChanged: (v) {
                  tick();
                  unawaited(mgr.setAutoOfflineFavs(v));
                },
              ),
            ),
            settingsDivider(cs),
            ListTile(
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              tileColor: Colors.transparent,
              leading: const SettingsIcon(Icons.playlist_add_check_rounded),
              title: Text(tr('Автоскачивание плейлистов')),
              subtitle: Text(
                plSubtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: PolySettingsSwitch(
                key: ValueKey('${p}_auto_pl_switch'),
                value: plAnyOn,
                onChanged: (v) {
                  tick();
                  unawaited(mgr.setAutoOfflinePlaylists(v));
                },
              ),
            ),
            settingsDivider(cs),
            ListTile(
              key: ValueKey('${p}_auto_pl_pick'),
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
              tileColor: Colors.transparent,
              leading: const SettingsIcon(Icons.checklist_rounded),
              title: Text(tr('Выбрать плейлисты')),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (plBadge.isNotEmpty) ...[
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2.5,
                      ),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: isFlow
                              ? ink.withValues(alpha: 0.22)
                              : cs.outlineVariant.withValues(alpha: 0.65),
                          width: 1,
                        ),
                        color: isFlow
                            ? ink.withValues(alpha: isDark ? 0.06 : 0.05)
                            : cs.primaryContainer.withValues(alpha: 0.55),
                      ),
                      child: Text(
                        plBadge,
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                          color: isFlow ? ink : cs.onPrimaryContainer,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                  ],
                  Icon(
                    Icons.chevron_right_rounded,
                    color: cs.onSurfaceVariant,
                  ),
                ],
              ),
              onTap: () {
                tick();
                unawaited(showAutoDownloadPlaylistsPicker(context));
              },
            ),
            if (isMobile && (favOn || plAnyOn)) ...[
              settingsDivider(cs),
              ListTile(
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 4,
                  vertical: 2,
                ),
                tileColor: Colors.transparent,
                leading: const SettingsIcon(Icons.wifi_rounded),
                title: Text(tr('Только по Wi-Fi')),
                subtitle: Text(
                  tr('Скачивать автоматически только при подключении к Wi-Fi'),
                ),
                trailing: PolySettingsSwitch(
                  key: ValueKey('${p}_auto_wifi_switch'),
                  value: wifiOnly,
                  onChanged: (v) {
                    tick();
                    unawaited(mgr.setAutoOfflineWifiOnly(v));
                  },
                ),
              ),
            ],
            settingsDivider(cs),
          ],
        );
      },
    );
  }
}
