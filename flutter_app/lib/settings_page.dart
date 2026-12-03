// Настройки: M3 Expressive grouped settings with dedicated folder subpages.
import 'package:dynamic_color/dynamic_color.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'dart:async' show unawaited;

import 'account_page.dart';
import 'anim_settings.dart';
import 'aod_studio.dart';
import 'api.dart';
import 'app_gradient.dart' show GradientPicker, appGradient, loadAppGradient, syncAccentToProfileTheme;
import 'app_icon.dart' show IconPicker, loadIconSettings;
import 'artist_page.dart' show downloadsVersion;
import 'avatar.dart';
import 'color_pipette.dart' show buildColorToolButtons, colorToHex, contrastingOnColor, isHexColorString, parseHexColor;
import 'confirm_dialog.dart';
import 'feedback_sheet.dart';
import 'i18n.dart';
import 'import_page.dart';
import 'library_page.dart' show sleepTimerSheet;
import 'main.dart' show audio, startupReport;
import 'notifications.dart' show NotificationSettingsPage;
import 'offline_manager.dart';
import 'player_extras.dart' show PillSwitch, equalizerSheet;
import 'profile_page.dart' show openPrivacySettings;
import 'profile_theme_source_card.dart' show ProfileThemeSourcePanel;
import 'smart_wave.dart' show setWaveShowStreak, waveShowStreak;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart';
import 'sync.dart' show lastSync;
import 'theme.dart' show accents, resolveAccentColor, themeAccent, wallpaperColors, wallpaperSeed;
import 'updater.dart';
import 'wave_sheet.dart' show StreakFireIcon, showWaveSheet;

/// «Вибрация при нажатиях» (default on), persisted in the engine settings.
final hapticsOn = ValueNotifier<bool>(true);

/// «Инкогнито» (default off): don't record listens, stats or search history.
final incognitoOn = ValueNotifier<bool>(false);

/// Listening cache on (default) / off.
final cacheOn = ValueNotifier<bool>(true);

String _streamKbps = '0';

Future<void> loadSettings() async {
  hapticsOn.value = (await getSetting(key: 'ui_haptics')) != '0';
  try {
    final palette = kIsWeb ? null : await DynamicColorPlugin.getCorePalette();
    if (palette != null) wallpaperSeed = Color(palette.primary.get(40));
    wallpaperColors.value = palette != null;
  } catch (_) {}
  final accent = await getSetting(key: 'ui_accent') ?? 'violet';
  themeAccent.value = accent == 'system' && !wallpaperColors.value ? 'violet' : accent;
  await loadIconSettings();
  await loadAppGradient();
  await loadAnimQuality();
  await loadAutoUpdateSetting();
  await loadLang();
  final inc = await getSetting(key: 'incognito');
  incognitoOn.value = inc == '1';
  cacheOn.value = (await getSetting(key: 'cache_enabled')) != '0';
  try {
    await setCacheEnabled(on_: cacheOn.value);
  } catch (_) {}
  final cl = int.tryParse(await getSetting(key: 'cache_limit_mb') ?? '') ?? 2048;
  try {
    await setCacheLimitMb(mb: BigInt.from(cl));
  } catch (_) {}
  final skRaw = await getSetting(key: 'stream_kbps');
  _streamKbps = (skRaw == '128' || skRaw == '64') ? skRaw! : '0';
  final sk = int.tryParse(_streamKbps) ?? 0;
  try {
    await setStreamQuality(maxKbps: sk);
  } catch (_) {}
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

/// Shared M3 Expressive rounded icon badge (38×38, borderRadius 12) for settings rows.
class SettingsIcon extends StatelessWidget {
  const SettingsIcon(this.icon, {super.key});
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: 38,
      height: 38,
      decoration: BoxDecoration(
        color: cs.secondaryContainer.withValues(alpha: .65),
        borderRadius: BorderRadius.circular(12),
      ),
      alignment: Alignment.center,
      child: Icon(icon, size: 20, color: cs.onSecondaryContainer),
    );
  }
}

/// Subtle hairline divider inside a 28px settings card, indented past the 38×38 icon badge.
Widget settingsDivider(ColorScheme cs) => Divider(
      height: 1,
      thickness: 0.5,
      indent: 68,
      endIndent: 20,
      color: cs.outlineVariant.withValues(alpha: .35),
    );

/// Shared M3 Expressive 28px grouped card with an uppercase primary section header.
class SettingsGroup extends StatelessWidget {
  const SettingsGroup({super.key, required this.title, required this.rows});
  final String title;
  final List<Widget> rows;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 20, 12, 8),
          child: Text(
            title.toUpperCase(),
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, letterSpacing: .8, color: cs.primary),
          ),
        ),
        Material(
          color: cs.surfaceContainer,
          borderRadius: BorderRadius.circular(28),
          clipBehavior: Clip.antiAlias,
          child: Column(children: rows),
        ),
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

String _qualityLabel(String kbps) => switch (kbps) {
      '128' => tr('Обычное'),
      '64' => tr('Экономия'),
      _ => tr('Авто'),
    };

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

/// Folder subpage: Оформление и иконка (3 separate 28px cards).
class ThemeSettingsPage extends StatelessWidget {
  const ThemeSettingsPage({super.key});

  @override
  Widget build(BuildContext context) {
    final narrow = MediaQuery.sizeOf(context).width < 380;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Оформление и иконка'))),
      body: _constrainSettingsBody(
        context,
        ListView(
          padding: EdgeInsets.fromLTRB(narrow ? 10 : 16, 0, narrow ? 10 : 16, 32),
          children: [
            SettingsGroup(title: tr('Акцентный цвет'), rows: const [AccentPicker()]),
            SettingsGroup(title: tr('Градиентный фон'), rows: const [GradientPicker()]),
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
                      leading: const SettingsIcon(Icons.aod_rounded),
                      title: const Text('Always-On Display (AOD)'),
                      subtitle: Text(
                        '${aodModeLabel(aodCfg.mode)} · ${aodTintLabel(aodCfg.tint)}',
                      ),
                      trailing: Icon(
                        Icons.chevron_right_rounded,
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
        ),
      ),
    );
  }
}

class AccentPicker extends StatelessWidget {
  const AccentPicker({super.key});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ValueListenableBuilder<String>(
      valueListenable: themeAccent,
      builder: (context, accent, _) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const SettingsIcon(Icons.color_lens_rounded),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    _accentLabel(accent),
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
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
                  isCustomSelected: isHexColorString(accent),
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
      ),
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
      if (sk == '128' || sk == '64' || sk == '0') {
        _kbps = sk!;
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
    final narrow = MediaQuery.sizeOf(context).width < 380;
    return Scaffold(
      appBar: AppBar(title: Text(tr('Звук и переходы'))),
      body: _constrainSettingsBody(
        context,
        ListView(
          padding: EdgeInsets.fromLTRB(narrow ? 10 : 16, 0, narrow ? 10 : 16, 32),
          children: [
            SettingsGroup(
              title: tr('Поток и переходы'),
              rows: [
                _Choice(
                  icon: Icons.high_quality_rounded,
                  title: tr('Качество потока'),
                  subtitle: tr('Для YouTube; влияет и на загрузки'),
                  child: PillSwitch(
                    dense: true,
                    items: [(null, tr('Авто')), (null, tr('Обычное')), (null, tr('Экономия'))],
                    selected: const ['0', '128', '64'].indexOf(_kbps).clamp(0, 2),
                    onChanged: (i) {
                      tick();
                      final v = const ['0', '128', '64'][i];
                      setState(() {
                        _kbps = v;
                        _streamKbps = v;
                      });
                      setSetting(key: 'stream_kbps', value: v);
                      setStreamQuality(maxKbps: int.parse(v));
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
                if (!kIsWeb) ...[
                  settingsDivider(cs),
                  SwitchListTile(
                    tileColor: Colors.transparent,
                    secondary: const SettingsIcon(Icons.volume_up_rounded),
                    title: Text(tr('Выравнивание громкости')),
                    subtitle: Text(tr('Одинаковый уровень между YouTube, SoundCloud и файлами')),
                    value: _normLoud,
                    onChanged: (v) async {
                      tick();
                      setState(() => _normLoud = v);
                      await audio.setLoudnessNorm(v);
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
                    tileColor: Colors.transparent,
                    leading: const SettingsIcon(Icons.equalizer_rounded),
                    title: Text(tr('Эквалайзер')),
                    subtitle: Text(tr('Частоты и пресеты звучания')),
                    trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
                    onTap: () {
                      tick();
                      equalizerSheet(context);
                    },
                  ),
                  settingsDivider(cs),
                ],
                ListTile(
                  tileColor: Colors.transparent,
                  leading: const SettingsIcon(Icons.waves_rounded),
                  title: Text(tr('Настройка Моей волны')),
                  subtitle: Text(tr('Настроение, характер и скрытые артисты')),
                  trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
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
    final narrow = MediaQuery.sizeOf(context).width < 380;
    final limitIdx = _limits.indexOf(_cacheLimit);
    return Scaffold(
      appBar: AppBar(title: Text(tr('Память и загрузки'))),
      body: _constrainSettingsBody(
        context,
        ListView(
          padding: EdgeInsets.fromLTRB(narrow ? 10 : 16, 0, narrow ? 10 : 16, 32),
          children: [
            SettingsGroup(
              title: tr('Офлайн-загрузки'),
              rows: [
                if (!kIsWeb) ...[
                  ValueListenableBuilder<bool>(
                    valueListenable: OfflineManager.instance.autoOfflineFavs,
                    builder: (context, on, _) => SwitchListTile(
                      tileColor: Colors.transparent,
                      secondary: const SettingsIcon(Icons.wifi_rounded),
                      title: Text(tr('Автозагрузка «Любимого» по Wi‑Fi')),
                      subtitle: Text(tr('Новые лайки автоматически скачиваются для офлайна')),
                      value: on,
                      onChanged: (v) {
                        tick();
                        OfflineManager.instance.setAutoOfflineFavs(v);
                      },
                    ),
                  ),
                  settingsDivider(cs),
                ],
                FutureBuilder<(int, double)>(
                  future: _downloads,
                  builder: (context, snap) {
                    final (n, mb) = snap.data ?? (0, 0.0);
                    return ListTile(
                      tileColor: Colors.transparent,
                      leading: const SettingsIcon(Icons.download_done_rounded),
                      title: Text(tr('Скачано для офлайна')),
                      subtitle: Text('$n · ${decimal(mb, mb < 10 ? 1 : 0)} ${tr('МБ')}'),
                      trailing: n == 0
                          ? null
                          : FilledButton.tonal(
                              style: FilledButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                shape: const StadiumBorder(),
                              ),
                              onPressed: () async {
                                if (!await showPolyConfirmDialog(
                                  context,
                                  title: tr('Удалить все загрузки?'),
                                  message: tr('Треки останутся в любимом и плейлистах, но без интернета играть не будут.'),
                                )) {
                                  return;
                                }
                                await clearDownloads();
                                await setSetting(key: 'flutter_downloads_v1', value: '');
                                if (mounted) setState(() => _downloads = downloadsSize());
                              },
                              child: Text(tr('Очистить')),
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
                  builder: (context, on, _) => SwitchListTile(
                    tileColor: Colors.transparent,
                    secondary: const SettingsIcon(Icons.save_alt_rounded),
                    title: Text(tr('Кешировать прослушанное')),
                    subtitle: Text(tr('Мгновенный старт треков и экономия трафика')),
                    value: on,
                    onChanged: (v) {
                      tick();
                      cacheOn.value = v;
                      setCacheEnabled(on_: v);
                      setSetting(key: 'cache_enabled', value: v ? '1' : '0');
                    },
                  ),
                ),
                settingsDivider(cs),
                FutureBuilder<(int, double)>(
                  future: _cache,
                  builder: (context, snap) {
                    final (n, mb) = snap.data ?? (0, 0.0);
                    return ListTile(
                      tileColor: Colors.transparent,
                      leading: const SettingsIcon(Icons.cached_rounded),
                      title: Text(tr('Занято в кеше')),
                      subtitle: Text('$n · ${decimal(mb, 1)} ${tr('МБ')}'),
                      trailing: FilledButton.tonal(
                        style: FilledButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          shape: const StadiumBorder(),
                        ),
                        onPressed: () async {
                          if (!await showPolyConfirmDialog(
                            context,
                            title: tr('Очистить кеш?'),
                            message: tr('Сохранённые в кеше прослушанные треки будут удалены с устройства.'),
                          )) {
                            return;
                          }
                          tick();
                          await clearCache();
                          if (mounted && context.mounted) {
                            setState(() => _cache = cacheSize());
                            ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Кеш очищен'))));
                          }
                        },
                        child: Text(tr('Очистить')),
                      ),
                    );
                  },
                ),
                settingsDivider(cs),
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

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, this.focusUpdates = false});

  final bool focusUpdates;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  final ScrollController _scrollCtrl = ScrollController();
  final GlobalKey _updateBannerKey = GlobalKey();
  final GlobalKey _aboutTileKey = GlobalKey();
  late Future<(int, double)> _downloads = downloadsSize();
  late Future<(int, double)> _cache = cacheSize();
  Future<Map<String, dynamic>?>? _update;
  String _version = '';
  bool _checking = false;
  bool _checkFailed = false;

  Future<Map<String, dynamic>?> get update => _update ??= _checkUpdate();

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
    PackageInfo.fromPlatform().then((info) {
      if (mounted) setState(() => _version = '${info.version} (${localAppBuild(info.buildNumber)})');
    });
    getSetting(key: 'stream_kbps').then((v) {
      if (mounted && (v == '128' || v == '64' || v == '0')) {
        setState(() => _streamKbps = v!);
      }
    });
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

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final mq = MediaQuery.of(context);
    final narrow = mq.size.width < 395 || mq.textScaler.scale(1.0) > 1.1;
    final list = ListTileTheme(
      data: narrow
          ? const ListTileThemeData(contentPadding: EdgeInsets.symmetric(horizontal: 12), horizontalTitleGap: 10, minLeadingWidth: 20)
          : const ListTileThemeData(contentPadding: EdgeInsets.symmetric(horizontal: 16, vertical: 2)),
      child: ListView(
        controller: _scrollCtrl,
        padding: EdgeInsets.fromLTRB(narrow ? 10 : 16, 4, narrow ? 10 : 16, 32),
        children: [
          // Top: Account card
          ValueListenableBuilder<Account?>(
            valueListenable: Api.instance.account,
            builder: (context, acc, _) {
              if (acc == null) return const SizedBox.shrink();
              return Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Material(
                  color: cs.surfaceContainer,
                  borderRadius: BorderRadius.circular(28),
                  clipBehavior: Clip.antiAlias,
                  child: ListTile(
                    tileColor: Colors.transparent,
                    contentPadding: EdgeInsets.symmetric(horizontal: narrow ? 12 : 16, vertical: 6),
                    leading: AccountAvatar(account: acc, radius: narrow ? 20 : 24),
                    title: AccountName(account: acc, style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 16)),
                    subtitle: ValueListenableBuilder<DateTime?>(
                      valueListenable: lastSync,
                      builder: (context, dt, _) {
                        final handle = (acc.username != null && acc.username!.isNotEmpty) ? '@${acc.username}' : null;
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
                    trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
                    onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => const AccountPage())),
                  ),
                ),
              );
            },
          ),
          // Top: Update banner ONLY when a real update is available
          FutureBuilder<Map<String, dynamic>?>(
            future: update,
            initialData: kIsWeb
                ? null
                : AppUpdater.instance.available?.toLegacyAndroidMap(),
            builder: (context, snap) {
              final rel = snap.data;
              if (rel == null) return const SizedBox.shrink();
              final url = rel['url'] as String?;
              return Padding(
                key: _updateBannerKey,
                padding: const EdgeInsets.only(top: 4),
                child: Card(
                  color: cs.tertiaryContainer,
                  margin: EdgeInsets.zero,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(Icons.system_update_rounded, color: cs.onTertiaryContainer),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Text(
                                tr('Доступно обновление {v}').replaceAll('{v}', rel['version_name'] as String? ?? ''),
                                style: TextStyle(color: cs.onTertiaryContainer, fontWeight: FontWeight.w800),
                              ),
                            ),
                          ],
                        ),
                        if (rel['notes'] != null) ...[
                          const SizedBox(height: 8),
                          Text(
                            rel['notes'] as String,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: cs.onTertiaryContainer),
                          ),
                        ],
                        const SizedBox(height: 12),
                        if (url != null) UpdateButton(release: rel),
                      ],
                    ),
                  ),
                ),
              );
            },
          ),

          // 1. Персонализация
          SettingsGroup(
            title: tr('Персонализация'),
            rows: [
              AnimatedBuilder(
                animation: Listenable.merge([themeAccent, appGradient]),
                builder: (context, _) => ListTile(
                  tileColor: Colors.transparent,
                  leading: const SettingsIcon(Icons.palette_rounded),
                  title: Text(tr('Оформление и иконка')),
                  subtitle: Text(
                    '${_accentLabel(themeAccent.value)} · ${appGradient.value.on ? tr('Градиент включён') : tr('Градиент выкл')}',
                  ),
                  trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
                  onTap: () {
                    tick();
                    Navigator.of(context).push(MaterialPageRoute(builder: (_) => const ThemeSettingsPage()));
                  },
                ),
              ),
              if (!kIsWeb) ...[
                settingsDivider(cs),
                ValueListenableBuilder<AodConfig>(
                  valueListenable: AodService.instance.config,
                  builder: (context, aodCfg, _) => ListTile(
                    tileColor: Colors.transparent,
                    leading: const SettingsIcon(Icons.aod_rounded),
                    title: const Text('Always-On Display (AOD)'),
                    subtitle: Text(
                      '${aodModeLabel(aodCfg.mode)} · ${aodCfg.autoScreenOff ? tr('Авто при блокировке') : tr('Глаз Poly, плеер и умные пиксели')}',
                    ),
                    trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
                    onTap: () {
                      tick();
                      Navigator.of(context).push(MaterialPageRoute(builder: (_) => const AodStudioPage()));
                    },
                  ),
                ),
              ],
              settingsDivider(cs),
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
                  return _Choice(
                    icon: Icons.motion_photos_on_rounded,
                    title: tr('Анимации и плавность'),
                    subtitle: sub,
                    child: PillSwitch(
                      items: [
                        (null, tr('Плавно')),
                        (null, tr('Экономно')),
                        (null, tr('Выкл')),
                      ],
                      selected: q.index,
                      onChanged: (i) {
                        tick();
                        unawaited(setAnimQuality(AnimationQuality.values[i]));
                      },
                    ),
                  );
                },
              ),
              settingsDivider(cs),
              ValueListenableBuilder<AnimPausePolicy>(
                valueListenable: animPausePolicy,
                builder: (context, policy, _) {
                  final sub = switch (policy) {
                    AnimPausePolicy.unfocused => tr(
                      'Пауза волн и свечения, когда окно не в фокусе или свёрнуто',
                    ),
                    AnimPausePolicy.minimized => tr(
                      'Пауза только при сворачивании приложения',
                    ),
                    AnimPausePolicy.never => tr(
                      'Волны и анимации не ставятся на паузу в фоне',
                    ),
                  };
                  return _Choice(
                    icon: Icons.energy_savings_leaf_rounded,
                    title: tr('Пауза анимаций в фоне'),
                    subtitle: sub,
                    child: PillSwitch(
                      items: [
                        (null, tr('Неактивно')),
                        (null, tr('Свёрнуто')),
                        (null, tr('Всегда')),
                      ],
                      selected: policy.index,
                      onChanged: (i) {
                        tick();
                        unawaited(setAnimPausePolicy(AnimPausePolicy.values[i]));
                      },
                    ),
                  );
                },
              ),
              settingsDivider(cs),
              ValueListenableBuilder<String>(
                valueListenable: appLang,
                builder: (context, lang, _) => _Choice(
                  icon: Icons.translate_rounded,
                  title: 'Язык / Language',
                  child: PillSwitch(
                    dense: true,
                    items: const [(null, 'Русский'), (null, 'English')],
                    selected: lang == 'en' ? 1 : 0,
                    onChanged: (i) {
                      tick();
                      setLang(i == 1 ? 'en' : 'ru');
                    },
                  ),
                ),
              ),
              settingsDivider(cs),
              ValueListenableBuilder<bool>(
                valueListenable: hapticsOn,
                builder: (context, on, _) => SwitchListTile(
                  tileColor: Colors.transparent,
                  secondary: const SettingsIcon(Icons.vibration_rounded),
                  title: Text(tr('Вибрация при нажатиях')),
                  subtitle: Text(tr('Лёгкий отклик кнопок')),
                  value: on,
                  onChanged: (v) {
                    hapticsOn.value = v;
                    if (v) HapticFeedback.selectionClick();
                    setSetting(key: 'ui_haptics', value: v ? '1' : '0');
                  },
                ),
              ),
              settingsDivider(cs),
              ValueListenableBuilder<bool>(
                valueListenable: waveShowStreak,
                builder: (context, on, _) => SwitchListTile(
                  tileColor: Colors.transparent,
                  secondary: Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: cs.secondaryContainer.withValues(alpha: .65),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    alignment: Alignment.center,
                    child: const StreakFireIcon(size: 20),
                  ),
                  title: Text(tr('Огонёк треков подряд')),
                  subtitle: Text(tr('Показывать серию рядом с «Моей волной»')),
                  value: on,
                  onChanged: (v) {
                    tick();
                    setWaveShowStreak(v);
                  },
                ),
              ),
            ],
          ),

          // 2. Звук и воспроизведение
          SettingsGroup(
            title: tr('Звук и воспроизведение'),
            rows: [
              ListTile(
                tileColor: Colors.transparent,
                leading: const SettingsIcon(Icons.tune_rounded),
                title: Text(tr('Звук и переходы')),
                subtitle: Text(
                  '${_qualityLabel(_streamKbps)} · ${audio.fadeSec == 0 ? tr('Переходы выкл') : tr('Переход {s} с').replaceAll('{s}', '${audio.fadeSec}')}',
                ),
                trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
                onTap: () async {
                  tick();
                  await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const PlaybackSettingsPage()));
                  if (mounted) setState(() {});
                },
              ),
              settingsDivider(cs),
              ListTile(
                tileColor: Colors.transparent,
                leading: const SettingsIcon(Icons.waves_rounded),
                title: Text(tr('Настройка Моей волны')),
                subtitle: Text(tr('Настроение, характер и скрытые артисты')),
                trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
                onTap: () async {
                  tick();
                  await showWaveSheet(context);
                  if (mounted) setState(() {});
                },
              ),
              settingsDivider(cs),
              ListTile(
                tileColor: Colors.transparent,
                leading: const SettingsIcon(Icons.bedtime_rounded),
                title: Text(tr('Таймер сна')),
                subtitle: Text(_sleepSubtitle()),
                trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
                onTap: () async {
                  tick();
                  await sleepTimerSheet(context);
                  if (mounted) setState(() {});
                },
              ),
            ],
          ),

          // 3. Общение и приватность
          SettingsGroup(
            title: tr('Общение и приватность'),
            rows: [
              ListTile(
                tileColor: Colors.transparent,
                leading: const SettingsIcon(Icons.notifications_rounded),
                title: Text(tr('Уведомления')),
                subtitle: Text(tr('Друзья, комментарии, лайки, обновления')),
                trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
                onTap: () {
                  tick();
                  Navigator.of(context).push(MaterialPageRoute(builder: (_) => const NotificationSettingsPage()));
                },
              ),
              settingsDivider(cs),
              ListTile(
                tileColor: Colors.transparent,
                leading: const SettingsIcon(Icons.shield_rounded),
                title: Text(tr('Приватность профиля')),
                subtitle: Text(tr('Статус, статистика, витрина, плейлисты, друзья, комментарии')),
                trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
                onTap: () {
                  tick();
                  openPrivacySettings(context);
                },
              ),
              settingsDivider(cs),
              ValueListenableBuilder<bool>(
                valueListenable: incognitoOn,
                builder: (context, on, _) => SwitchListTile(
                  tileColor: Colors.transparent,
                  secondary: const SettingsIcon(Icons.visibility_off_rounded),
                  title: Text(tr('Режим инкогнито')),
                  subtitle: Text(tr('Не записывать прослушивания, статистику и историю поиска')),
                  value: on,
                  onChanged: (v) {
                    tick();
                    incognitoOn.value = v;
                    setSetting(key: 'incognito', value: v ? '1' : '0');
                  },
                ),
              ),
            ],
          ),

          // 4. Память и данные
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
                      tileColor: Colors.transparent,
                      leading: const SettingsIcon(Icons.folder_rounded),
                      title: Text(tr('Память и загрузки')),
                      subtitle: Text(
                        tr('Кеш {c} МБ · Загрузки {d} МБ').replaceAll('{c}', cMb).replaceAll('{d}', dMb),
                      ),
                      trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
                      onTap: () async {
                        tick();
                        await Navigator.of(context).push(MaterialPageRoute(builder: (_) => const StorageSettingsPage()));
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
              ListTile(
                tileColor: Colors.transparent,
                leading: const SettingsIcon(Icons.move_down_rounded),
                title: Text(tr('Перенос медиатеки')),
                subtitle: Text(tr('Spotify, Яндекс, YouTube, SoundCloud')),
                trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
                onTap: () {
                  tick();
                  openImport(context);
                },
              ),
            ],
          ),

          const FeedbackSettingsCard(),

          // 5. О приложении
          SettingsGroup(
            title: tr('О приложении'),
            rows: [
              FutureBuilder<Map<String, dynamic>?>(
                future: update,
                initialData: kIsWeb
                    ? null
                    : AppUpdater.instance.available?.toLegacyAndroidMap(),
                builder: (context, snap) {
                  final rel = snap.data;
                  final status = _checking
                      ? tr('Проверяю обновления…')
                      : _checkFailed
                          ? tr('Нет связи с сервером')
                          : rel != null
                              ? tr('Доступно обновление {v}').replaceAll('{v}', rel['version_name'] as String? ?? '')
                              : tr('Актуальная версия');
                  final sub = _version.isEmpty ? status : '$_version · $status';
                  return ListTile(
                    key: _aboutTileKey,
                    tileColor: Colors.transparent,
                    leading: const SettingsIcon(Icons.info_outline_rounded),
                    title: const Text('Poly Music'),
                    subtitle: Text(sub),
                    trailing: kIsWeb
                        ? null
                        : _checking
                            ? const SizedBox(
                                width: 22,
                                height: 22,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : FilledButton.tonal(
                                style: FilledButton.styleFrom(
                                  visualDensity: VisualDensity.compact,
                                  shape: const StadiumBorder(),
                                  padding: EdgeInsets.symmetric(horizontal: narrow ? 10 : 14, vertical: 6),
                                ),
                                onPressed: _refreshUpdate,
                                child: Text(tr('Проверить')),
                              ),
                  );
                },
              ),
              if (!kIsWeb) ...[
                settingsDivider(cs),
                ValueListenableBuilder<bool>(
                  valueListenable: autoUpdateOn,
                  builder: (context, on, _) => SwitchListTile(
                    tileColor: Colors.transparent,
                    secondary: const SettingsIcon(Icons.autorenew_rounded),
                    title: Text(tr('Автообновление в фоне')),
                    subtitle: Text(tr('Скачивает обновления автоматически в фоне')),
                    value: on,
                    onChanged: (v) {
                      tick();
                      unawaited(setAutoUpdateEnabled(v));
                    },
                  ),
                ),
              ],
              if (startupReport.isNotEmpty && Api.instance.account.value?.tester == true) ...[
                settingsDivider(cs),
                ListTile(
                  tileColor: Colors.transparent,
                  leading: const SettingsIcon(Icons.timer_outlined),
                  title: Text(tr('Запуск, мс')),
                  subtitle: Text(startupReport),
                  onLongPress: () => Clipboard.setData(ClipboardData(text: startupReport)),
                ),
              ],
            ],
          ),
        ],
      ),
    );

    return Scaffold(
      appBar: AppBar(title: Text(tr('Настройки'))),
      body: _constrainSettingsBody(context, list),
    );
  }
}
