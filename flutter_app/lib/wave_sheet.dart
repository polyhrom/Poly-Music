// Consecutive-tracks streak fire badge («Огонёк треков подряд»), vector flame icon,
// and M3 Expressive «Настройка Моей волны» subpage (WaveSettingsPage).
import 'dart:async' show unawaited;

import 'package:flutter/material.dart';

import 'api.dart' show Api;
import 'confirm_dialog.dart';
import 'desktop/desktop_dialogs.dart' show showDesktopWaveDialog;
import 'desktop/desktop_theme_tokens.dart' show DesktopNavScope;
import 'flow_surface.dart' show FlowHalftoneCornerAccent;
import 'i18n.dart';
import 'main.dart' show audio;
import 'poly_liquid_loader.dart' show PolyLiquidLoader;
import 'poly_minimal_icons.dart' show PolyIconKind, PolyMinimalIcon;
import 'poly_settings_controls.dart' show PolySettingsSwitch;
import 'responsive.dart';
import 'settings_page.dart' show SettingsGroup, SettingsIcon, settingsDivider, tick;
import 'smart_wave.dart';
import 'src/rust/api/library.dart' show FollowedArtist, followed;
import 'theme.dart' show isFlowSurfacePreset;
import 'wave_taste_picker.dart'
    show WaveFollowedArtistsPreview, openWaveTastePickerPage;

const _moodItems = <(int, String, IconData)>[
  (0, 'Любое', Icons.auto_awesome_rounded),
  (1, 'Грустное', Icons.water_drop_rounded),
  (2, 'Бодрое', Icons.bolt_rounded),
  (3, 'Спокойное', Icons.spa_rounded),
  (4, 'Мрачное', Icons.dark_mode_rounded),
];

const _charItems = <(int, String, IconData)>[
  (0, 'Всё', Icons.all_inclusive_rounded),
  (1, 'Любимое', Icons.favorite_rounded),
  (2, 'Незнакомое', Icons.explore_rounded),
  (3, 'Популярное', Icons.trending_up_rounded),
];

String waveMoodLabel(int v) => _moodItems.firstWhere((e) => e.$1 == v, orElse: () => _moodItems[0]).$2;
String waveCharLabel(int v) => _charItems.firstWhere((e) => e.$1 == v, orElse: () => _charItems[0]).$2;

/// Zero-dependency crisp vector Poly Eye flame matching `assets/icons/streak_fire.svg`
/// (spiky Poly flame silhouette + iconic Poly almond eye core + pupil; supports optional [color] cutout mode for AOD).
class StreakFireIcon extends StatelessWidget {
  const StreakFireIcon({super.key, this.size = 16, this.color});

  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: size,
      child: CustomPaint(
        size: Size.square(size),
        painter: StreakFirePainter(color: color),
      ),
    );
  }
}

class StreakFirePainter extends CustomPainter {
  const StreakFirePainter({this.color});

  final Color? color;

  static final Path _outerPath = _buildOuterPath();
  static final Path _eyePath = _buildEyePath();
  static final Path _pupilPath = _buildPupilPath();
  static final Path _cutoutSilhouette = _buildCutoutSilhouette();

  static Path _buildOuterPath() => Path()
    ..moveTo(11.4, 1.5)
    ..cubicTo(13.6, 4.0, 14.4, 6.5, 14.1, 8.8)
    ..cubicTo(15.2, 7.8, 16.5, 6.5, 17.3, 5.2)
    ..cubicTo(19.4, 8.2, 19.9, 11.4, 19.8, 14.4)
    ..cubicTo(19.6, 19.3, 16.2, 22.5, 12.0, 22.5)
    ..cubicTo(7.6, 22.5, 4.2, 19.2, 4.3, 14.4)
    ..cubicTo(4.3, 11.7, 4.6, 9.3, 5.0, 7.2)
    ..cubicTo(6.2, 8.2, 7.2, 9.1, 7.9, 9.5)
    ..cubicTo(8.2, 6.8, 9.4, 4.0, 11.4, 1.5)
    ..close();

  static Path _buildEyePath() => Path()
    ..moveTo(6.9, 16.4)
    ..quadraticBezierTo(11.9, 9.4, 17.1, 15.6)
    ..quadraticBezierTo(12.0, 15.6, 6.9, 16.4)
    ..close();

  static Path _buildPupilPath() =>
      Path()..addOval(Rect.fromCircle(center: const Offset(12.2, 14.1), radius: 1.58));

  static Path _buildCutoutSilhouette() {
    final withoutEye = Path.combine(PathOperation.difference, _outerPath, _eyePath);
    return Path.combine(PathOperation.union, withoutEye, _pupilPath);
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final sx = size.width / 24.0;
    final sy = size.height / 24.0;
    canvas.save();
    canvas.scale(sx, sy);

    final mono = color;
    if (mono != null) {
      canvas.drawPath(
        _cutoutSilhouette,
        Paint()
          ..color = mono
          ..style = PaintingStyle.fill
          ..isAntiAlias = true,
      );
      canvas.restore();
      return;
    }

    final outerPaint = Paint()
      ..style = PaintingStyle.fill
      ..isAntiAlias = true
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0xFFFFE047), Color(0xFFFF7A00), Color(0xFFFF2E54)],
        stops: [0.0, 0.48, 1.0],
      ).createShader(const Rect.fromLTRB(4.2, 1.5, 19.9, 22.5));

    final eyePaint = Paint()
      ..style = PaintingStyle.fill
      ..isAntiAlias = true
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0xFFFFFDF5), Color(0xFFFFE082)],
      ).createShader(const Rect.fromLTRB(6.9, 12.5, 17.1, 16.4));

    final pupilPaint = Paint()
      ..color = const Color(0xFF1E0613)
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;

    canvas.drawPath(_outerPath, outerPaint);
    canvas.drawPath(_eyePath, eyePaint);
    canvas.drawPath(_pupilPath, pupilPaint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant StreakFirePainter oldDelegate) => oldDelegate.color != color;
}

/// Consecutive-tracks streak pill (`[flame] 12`), shown only when [waveShowStreak]
/// is enabled and `streak > 0`.
class WaveStreakBadge extends StatelessWidget {
  const WaveStreakBadge({super.key, this.compact = false});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final layout = ScreenLayout.of(context);
    final ultra = layout.isUltraCompact;
    final flow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return ClampedTextScale.chrome(
      child: ValueListenableBuilder<bool>(
        valueListenable: waveShowStreak,
        builder: (context, show, _) {
          if (!show) return const SizedBox.shrink();
          return ValueListenableBuilder<WaveStreakState>(
            valueListenable: waveStreak,
            builder: (context, st, _) {
              if (st.streak <= 0) return const SizedBox.shrink();
              final bg = flow
                  ? const Color(0xFFFF6D2E).withValues(alpha: 0.14)
                  : Color.alphaBlend(
                      const Color(0xFFFF6D2E).withValues(alpha: 0.16),
                      cs.surfaceContainerHighest,
                    );
              final fg = flow
                  ? (isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012))
                  : cs.onSurface;
              return Container(
                padding: EdgeInsets.symmetric(
                  horizontal: compact ? (ultra ? 8 : 10) : 12,
                  vertical: compact ? (ultra ? 4 : 5) : 6,
                ),
                decoration: BoxDecoration(
                  color: bg,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(
                    color: const Color(0xFFFF8A3D).withValues(alpha: flow ? 0.36 : 0.28),
                  ),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    StreakFireIcon(size: compact ? (ultra ? 14 : 16) : 18),
                    const SizedBox(width: 5),
                    Flexible(
                      child: Text(
                        '${st.streak}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: compact ? (ultra ? 12 : 13) : 14,
                          fontWeight: FontWeight.w800,
                          color: fg,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ],
                ),
              );
            },
          );
        },
      ),
    );
  }
}

/// 100% opaque circular selection indicator for M3 Expressive single-select rows
/// (replaces Material's semi-transparent ChoiceChip checkmark overlay).
class _OpaqueCheck extends StatelessWidget {
  const _OpaqueCheck({required this.selected});

  final bool selected;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    if (selected) {
      return Container(
        width: 24,
        height: 24,
        decoration: BoxDecoration(
          color: cs.primary,
          shape: BoxShape.circle,
        ),
        alignment: Alignment.center,
        child: Icon(Icons.check_rounded, size: 16, color: cs.onPrimary),
      );
    }
    return Container(
      width: 24,
      height: 24,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: cs.outlineVariant, width: 1.5),
      ),
    );
  }
}

/// Pushes [WaveSettingsPage] (or opens desktop dialog) and rebuilds the active wave queue if parameters changed.
Future<void> showWaveSheet(BuildContext context, {VoidCallback? onChanged}) async {
  if (DesktopNavScope.peek(context) != null) {
    return showDesktopWaveDialog(context, onChanged: onChanged);
  }
  refreshWaveState();
  final initMood = waveMood.value;
  final initChar = waveCharacter.value;
  final initDur = waveDurationFilter.value;

  await Navigator.of(context).push<void>(
    MaterialPageRoute(builder: (_) => const WaveSettingsPage()),
  );

  if (waveMood.value != initMood ||
      waveCharacter.value != initChar ||
      waveDurationFilter.value != initDur) {
    onChanged?.call();
    if (audio.isWave) {
      unawaited(audio.rebuildWaveQueue(smartWave).catchError((_) {}));
    }
  }
}

/// M3 Expressive subpage for tuning «Моя волна» inside Settings.
class WaveSettingsPage extends StatefulWidget {
  const WaveSettingsPage({super.key});

  @override
  State<WaveSettingsPage> createState() => _WaveSettingsPageState();
}

class _WaveSettingsPageState extends State<WaveSettingsPage> {
  bool _shaking = false;
  List<FollowedArtist> _followedArtists = const [];

  @override
  void initState() {
    super.initState();
    unawaited(_loadFollowedPreview());
  }

  Future<void> _loadFollowedPreview() async {
    try {
      final list = await followed();
      if (mounted) setState(() => _followedArtists = list);
    } catch (_) {}
  }

  Future<void> _openTastePicker() async {
    tick();
    await openWaveTastePickerPage(context);
    if (mounted) unawaited(_loadFollowedPreview());
  }

  Future<void> _onShakeWave() async {
    if (_shaking) return;
    tick();
    setState(() => _shaking = true);
    final gen = Api.instance.sessionGeneration;
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final ok = await shakeSmartWave();
      if (!mounted || Api.instance.sessionGeneration != gen) return;
      if (!ok) {
        messenger?.showSnackBar(
          SnackBar(content: Text(tr('Не удалось обновить волну — попробуй ещё раз'))),
        );
        return;
      }
      if (audio.isWave) {
        unawaited(audio.rebuildWaveQueue(smartWave).catchError((_) {}));
      }
      messenger?.showSnackBar(
        SnackBar(content: Text(tr('Волна встряхнута — подбираю свежий поток'))),
      );
    } catch (_) {
      if (mounted && Api.instance.sessionGeneration == gen) {
        messenger?.showSnackBar(
          SnackBar(content: Text(tr('Не удалось обновить волну — попробуй ещё раз'))),
        );
      }
    } finally {
      if (mounted) setState(() => _shaking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (isFlowSurfacePreset()) {
      return _buildFlowWaveSettings(context);
    }
    final cs = Theme.of(context).colorScheme;
    final mq = MediaQuery.of(context);
    final w = mq.size.width;
    final narrow = w < 395 || mq.textScaler.scale(1.0) > 1.1;

    final list = ListTileTheme(
      data: narrow
          ? const ListTileThemeData(
              contentPadding: EdgeInsets.symmetric(horizontal: 12),
              horizontalTitleGap: 10,
              minLeadingWidth: 20,
            )
          : const ListTileThemeData(
              contentPadding: EdgeInsets.symmetric(horizontal: 16, vertical: 2),
            ),
      child: ListView(
        padding: EdgeInsets.fromLTRB(narrow ? 10 : 16, 4, narrow ? 10 : 16, 32),
        children: [
          ValueListenableBuilder<WaveStreakState>(
            valueListenable: waveStreak,
            builder: (context, st, _) {
              if (st.streak <= 0 && st.best <= 0) return const SizedBox.shrink();
              return Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Material(
                  color: cs.surfaceContainer,
                  borderRadius: BorderRadius.circular(28),
                  clipBehavior: Clip.antiAlias,
                  child: ListTile(
                    tileColor: Colors.transparent,
                    leading: Container(
                      width: 38,
                      height: 38,
                      decoration: BoxDecoration(
                        color: const Color(0xFFFF6D2E).withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(12),
                      ),
                      alignment: Alignment.center,
                      child: const StreakFireIcon(size: 20),
                    ),
                    title: Text(
                      tr('Серия треков подряд'),
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    subtitle: Text(tr('Рекорд: {n}').replaceAll('{n}', '${st.best}')),
                    trailing: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      decoration: BoxDecoration(
                        color: cs.secondaryContainer,
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        '${st.streak}',
                        style: TextStyle(
                          fontWeight: FontWeight.w800,
                          color: cs.onSecondaryContainer,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
          ValueListenableBuilder<int>(
            valueListenable: waveMood,
            builder: (context, cur, _) => SettingsGroup(
              title: tr('Настроение'),
              rows: [
                for (var i = 0; i < _moodItems.length; i++) ...[
                  if (i > 0) settingsDivider(cs),
                  ListTile(
                    tileColor: Colors.transparent,
                    leading: SettingsIcon(_moodItems[i].$3),
                    title: Text(
                      tr(_moodItems[i].$2),
                      style: TextStyle(
                        fontWeight: cur == _moodItems[i].$1 ? FontWeight.w700 : FontWeight.w500,
                      ),
                    ),
                    trailing: _OpaqueCheck(selected: cur == _moodItems[i].$1),
                    onTap: () {
                      tick();
                      setWaveMood(_moodItems[i].$1);
                    },
                  ),
                ],
              ],
            ),
          ),
          AnimatedBuilder(
            animation: Listenable.merge([waveWarm, waveListenedCount, waveCharacter]),
            builder: (context, _) {
              final unlocked = waveWarm.value || waveListenedCount.value >= 30;
              final cnt = waveListenedCount.value;
              final cur = waveCharacter.value;
              return SettingsGroup(
                title: tr('Характер'),
                rows: [
                  for (var i = 0; i < _charItems.length; i++) ...[
                    if (i > 0) settingsDivider(cs),
                    Builder(builder: (context) {
                      final item = _charItems[i];
                      final locked = !unlocked && item.$1 != 0;
                      final selected = cur == item.$1;
                      return ListTile(
                        tileColor: Colors.transparent,
                        enabled: !locked,
                        leading: SettingsIcon(item.$3),
                        title: Text(
                          tr(item.$2),
                          style: TextStyle(
                            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                          ),
                        ),
                        trailing: locked
                            ? Icon(Icons.lock_outline_rounded, size: 20, color: cs.onSurfaceVariant)
                            : _OpaqueCheck(selected: selected),
                        onTap: locked
                            ? null
                            : () {
                                tick();
                                setWaveCharacter(item.$1);
                              },
                      );
                    }),
                  ],
                  if (!unlocked) ...[
                    settingsDivider(cs),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                      child: Row(
                        children: [
                          Icon(Icons.info_outline_rounded, size: 16, color: cs.onSurfaceVariant),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Text(
                              tr('Откроется после 30 треков ({n}/30)').replaceAll('{n}', '${cnt.clamp(0, 30)}'),
                              style: TextStyle(fontSize: 12, color: cs.onSurfaceVariant),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              );
            },
          ),
          SettingsGroup(
            title: tr('Параметры волны'),
            rows: [
              ValueListenableBuilder<bool>(
                valueListenable: waveDurationFilter,
                builder: (context, v, _) => SwitchListTile(
                  tileColor: Colors.transparent,
                  secondary: const SettingsIcon(Icons.timelapse_rounded),
                  title: Text(tr('Фильтр длительности (1–15 мин)')),
                  value: v,
                  onChanged: (nv) {
                    tick();
                    setWaveDurationFilter(nv);
                  },
                ),
              ),
              settingsDivider(cs),
              ValueListenableBuilder<bool>(
                valueListenable: waveShowStreak,
                builder: (context, v, _) => SwitchListTile(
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
                  value: v,
                  onChanged: (nv) {
                    tick();
                    setWaveShowStreak(nv);
                  },
                ),
              ),
              ValueListenableBuilder<List<WaveBanEntry>>(
                valueListenable: waveBans,
                builder: (context, bans, _) => Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    settingsDivider(cs),
                    ListTile(
                      tileColor: Colors.transparent,
                      leading: const SettingsIcon(Icons.favorite_outline_rounded),
                      title: Text(tr('Любимые артисты')),
                      subtitle: Text(tr('Выбери исполнителей — волна подстроится под них')),
                      trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
                      onTap: _openTastePicker,
                    ),
                    settingsDivider(cs),
                    ListTile(
                      tileColor: Colors.transparent,
                      leading: const SettingsIcon(Icons.shuffle_rounded),
                      title: Text(tr('Встряхнуть волну')),
                      subtitle: Text(tr('Сменить текущее направление и открыть свежих артистов')),
                      trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
                      onTap: _shaking ? null : _onShakeWave,
                    ),
                    settingsDivider(cs),
                    ListTile(
                      tileColor: Colors.transparent,
                      leading: const SettingsIcon(Icons.person_off_rounded),
                      title: Text(tr('Скрытые исполнители ({n})').replaceAll('{n}', '${bans.length}')),
                      subtitle: bans.isEmpty ? Text(tr('Список пуст')) : null,
                      trailing: Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
                      onTap: () {
                        tick();
                        _showBansDialog(context);
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );

    return Scaffold(
      appBar: AppBar(
        title: Text(tr('Настройка Моей волны')),
        actions: [
          AnimatedBuilder(
            animation: Listenable.merge([waveMood, waveCharacter]),
            builder: (context, _) {
              if (waveMood.value == 0 && waveCharacter.value == 0) {
                return const SizedBox.shrink();
              }
              return TextButton(
                onPressed: () async {
                  if (!await showPolyConfirmDialog(
                    context,
                    title: tr('Сбросить настройки волны?'),
                    message: tr('Настроение и характер «Моей волны» вернутся к значениям по умолчанию.'),
                    isDanger: false,
                  )) {
                    return;
                  }
                  tick();
                  setWaveMood(0);
                  setWaveCharacter(0);
                },
                child: Text(tr('Сбросить')),
              );
            },
          ),
        ],
      ),
      body: w >= 680
          ? Align(
              alignment: Alignment.topCenter,
              child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 680), child: list),
            )
          : list,
    );
  }

  Widget _buildFlowWaveSettings(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final pillBg = isDark ? const Color(0xFF111318) : const Color(0xFFECEAE3);
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final ink2 = isDark ? const Color(0xFF8E95A3) : const Color(0xFF6B6B73);
    final ink3 = ink.withValues(alpha: isDark ? 0.42 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.11 : 0.10);
    final hairlineSub = ink.withValues(alpha: 0.09);
    final ctaBg = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final ctaFg = isDark ? const Color(0xFF000000) : const Color(0xFFFFFFFF);
    final w = MediaQuery.sizeOf(context).width;

    const moodDots = <Color>[
      Color(0xFF8E8E98),
      Color(0xFF60A5FA),
      Color(0xFFFF9F2E),
      Color(0xFF34D399),
      Color(0xFFA78BFA),
    ];

    Widget kicker(String left, [String? right]) => Padding(
          padding: const EdgeInsets.only(top: 18, bottom: 9),
          child: Row(
            children: [
              Text(
                left.toUpperCase(),
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 1.3,
                  color: ink3,
                ),
              ),
              const Spacer(),
              if (right != null)
                Text(
                  right.toUpperCase(),
                  style: TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w600,
                    letterSpacing: 1.1,
                    color: ink3,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
            ],
          ),
        );

    final content = ListView(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 36),
      children: [
        ValueListenableBuilder<WaveStreakState>(
          valueListenable: waveStreak,
          builder: (context, st, _) {
            if (st.streak <= 0 && st.best <= 0) return const SizedBox.shrink();
            return Container(
              margin: const EdgeInsets.only(top: 4),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: bg,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: hairline),
              ),
              child: Row(
                children: [
                  Container(
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: const Color(0xFFFF6D2E).withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: const Color(0xFFFF8A3D).withValues(alpha: 0.32),
                      ),
                    ),
                    alignment: Alignment.center,
                    child: const StreakFireIcon(size: 18),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          tr('Серия треков подряд'),
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            color: ink,
                          ),
                        ),
                        const SizedBox(height: 1),
                        Text(
                          tr('Рекорд: {n}').replaceAll('{n}', '${st.best}'),
                          style: TextStyle(fontSize: 11.5, color: ink2),
                        ),
                      ],
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 5),
                    decoration: BoxDecoration(
                      color: ctaBg,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '${st.streak}',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w800,
                        color: ctaFg,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ],
              ),
            );
          },
        ),
        kicker(tr('Настроение'), '${_moodItems.length}'),
        ValueListenableBuilder<int>(
          valueListenable: waveMood,
          builder: (context, cur, _) => Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (var i = 0; i < _moodItems.length; i++)
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    tick();
                    setWaveMood(_moodItems[i].$1);
                  },
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 160),
                    curve: Curves.easeOutCubic,
                    height: 36,
                    padding: const EdgeInsets.symmetric(horizontal: 14),
                    decoration: BoxDecoration(
                      color: cur == _moodItems[i].$1 ? ctaBg : bg,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(
                        color: cur == _moodItems[i].$1 ? ctaBg : hairline,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 6.5,
                          height: 6.5,
                          decoration: BoxDecoration(
                            color: moodDots[i % moodDots.length],
                            shape: BoxShape.circle,
                          ),
                        ),
                        const SizedBox(width: 7),
                        Text(
                          tr(_moodItems[i].$2),
                          style: TextStyle(
                            fontSize: 12.8,
                            fontWeight: cur == _moodItems[i].$1
                                ? FontWeight.w700
                                : FontWeight.w600,
                            color: cur == _moodItems[i].$1 ? ctaFg : ink,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
        AnimatedBuilder(
          animation: Listenable.merge([waveWarm, waveListenedCount, waveCharacter]),
          builder: (context, _) {
            final unlocked = waveWarm.value || waveListenedCount.value >= 30;
            final cnt = waveListenedCount.value;
            final cur = waveCharacter.value;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                kicker(
                  tr('Характер'),
                  unlocked ? '30/30' : '${cnt.clamp(0, 30)}/30',
                ),
                GridView.count(
                  crossAxisCount: 2,
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 8,
                  childAspectRatio: 2.65,
                  children: [
                    for (final item in _charItems)
                      Builder(builder: (context) {
                        final locked = !unlocked && item.$1 != 0;
                        final selected = !locked && cur == item.$1;
                        return GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: locked
                              ? null
                              : () {
                                  tick();
                                  setWaveCharacter(item.$1);
                                },
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 160),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              color: selected ? ctaBg : bg,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: selected
                                    ? ctaBg
                                    : (locked ? hairlineSub : hairline),
                              ),
                            ),
                            child: Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    tr(item.$2),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: selected
                                          ? FontWeight.w700
                                          : FontWeight.w600,
                                      color: locked
                                          ? ink3
                                          : (selected ? ctaFg : ink),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                if (locked)
                                  Icon(
                                    Icons.lock_outline_rounded,
                                    size: 15,
                                    color: ink3,
                                  )
                                else if (selected)
                                  Container(
                                    width: 18,
                                    height: 18,
                                    decoration: BoxDecoration(
                                      color: ctaFg,
                                      shape: BoxShape.circle,
                                    ),
                                    alignment: Alignment.center,
                                    child: PolyMinimalIcon(
                                      PolyIconKind.check,
                                      size: 11,
                                      color: ctaBg,
                                      strokeWidth: 2.0,
                                    ),
                                  )
                                else
                                  Container(
                                    width: 18,
                                    height: 18,
                                    decoration: BoxDecoration(
                                      shape: BoxShape.circle,
                                      border: Border.all(color: hairline, width: 1.2),
                                    ),
                                  ),
                              ],
                            ),
                          ),
                        );
                      }),
                  ],
                ),
                if (!unlocked)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      tr('Откроется после 30 треков ({n}/30)')
                          .replaceAll('{n}', '${cnt.clamp(0, 30)}'),
                      style: TextStyle(fontSize: 11.5, color: ink3),
                    ),
                  ),
              ],
            );
          },
        ),
        kicker(tr('Параметры волны')),
        DecoratedBox(
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: hairline),
          ),
          child: Material(
            type: MaterialType.transparency,
            borderRadius: BorderRadius.circular(14),
            clipBehavior: Clip.antiAlias,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ValueListenableBuilder<bool>(
                  valueListenable: waveDurationFilter,
                  builder: (context, v, _) => Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 12,
                    ),
                    child: Row(
                      children: [
                        PolyMinimalIcon(
                          PolyIconKind.clock,
                          size: 17,
                          color: ink2,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            tr('Фильтр длительности (1–15 мин)'),
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: ink,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        PolySettingsSwitch(
                          value: v,
                          onChanged: (nv) {
                            tick();
                            setWaveDurationFilter(nv);
                          },
                        ),
                      ],
                    ),
                  ),
                ),
                Divider(height: 1, thickness: 1, color: hairlineSub),
                ValueListenableBuilder<bool>(
                  valueListenable: waveShowStreak,
                  builder: (context, v, _) => Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 12,
                    ),
                    child: Row(
                      children: [
                        PolyMinimalIcon(
                          PolyIconKind.flame,
                          size: 17,
                          color: ink2,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                tr('Огонёк треков подряд'),
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: ink,
                                ),
                              ),
                              const SizedBox(height: 1),
                              Text(
                                tr('Показывать серию рядом с «Моей волной»'),
                                style: TextStyle(fontSize: 11.5, color: ink2),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(width: 10),
                        PolySettingsSwitch(
                          value: v,
                          onChanged: (nv) {
                            tick();
                            setWaveShowStreak(nv);
                          },
                        ),
                      ],
                    ),
                  ),
                ),
                Divider(height: 1, thickness: 1, color: hairlineSub),
                InkWell(
                  onTap: _openTastePicker,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 12,
                    ),
                    child: Row(
                      children: [
                        PolyMinimalIcon(
                          PolyIconKind.heart,
                          size: 17,
                          color: ink2,
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                tr('Любимые артисты'),
                                style: TextStyle(
                                  fontSize: 13.5,
                                  fontWeight: FontWeight.w600,
                                  color: ink,
                                ),
                              ),
                              const SizedBox(height: 1),
                              Text(
                                tr('Выбери исполнителей — волна подстроится под них'),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 11.5, color: ink2),
                              ),
                            ],
                          ),
                        ),
                        if (_followedArtists.isNotEmpty) ...[
                          const SizedBox(width: 10),
                          WaveFollowedArtistsPreview(
                            artists: [
                              for (final a in _followedArtists)
                                (name: a.name, avatar: a.avatar),
                            ],
                            cutoutColor: bg,
                          ),
                        ],
                        const SizedBox(width: 6),
                        PolyMinimalIcon(
                          PolyIconKind.chevronRight,
                          size: 16,
                          color: ink3,
                        ),
                      ],
                    ),
                  ),
                ),
                Divider(height: 1, thickness: 1, color: hairlineSub),
                InkWell(
                  onTap: _shaking ? null : _onShakeWave,
                  child: Opacity(
                    opacity: _shaking ? 0.55 : 1.0,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 12,
                      ),
                      child: Row(
                        children: [
                          PolyMinimalIcon(
                            PolyIconKind.shuffle,
                            size: 17,
                            color: ink2,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  tr('Встряхнуть волну'),
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                    color: ink,
                                  ),
                                ),
                                const SizedBox(height: 1),
                                Text(
                                  tr('Сменить текущее направление и открыть свежих артистов'),
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 11.5, color: ink2),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 10),
                          if (_shaking)
                            SizedBox.square(
                              dimension: 15,
                              child: PolyLiquidLoader(
                                strokeWidth: 1.8,
                                color: ink2,
                              ),
                            )
                          else
                            PolyMinimalIcon(
                              PolyIconKind.chevronRight,
                              size: 16,
                              color: ink3,
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
                Divider(height: 1, thickness: 1, color: hairlineSub),
                ValueListenableBuilder<List<WaveBanEntry>>(
                  valueListenable: waveBans,
                  builder: (context, bans, _) => InkWell(
                    onTap: () {
                      tick();
                      _showBansDialog(context);
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 12,
                      ),
                      child: Row(
                        children: [
                          PolyMinimalIcon(
                            PolyIconKind.ban,
                            size: 17,
                            color: ink2,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  tr('Скрытые исполнители ({n})')
                                      .replaceAll('{n}', '${bans.length}'),
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                    color: ink,
                                  ),
                                ),
                                if (bans.isEmpty)
                                  Text(
                                    tr('Список пуст'),
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: ink2,
                                    ),
                                  ),
                              ],
                            ),
                          ),
                          if (bans.isNotEmpty) ...[
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: pillBg,
                                borderRadius: BorderRadius.circular(999),
                                border: Border.all(color: hairline),
                              ),
                              child: Text(
                                '${bans.length}',
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: ink,
                                  fontFeatures: const [
                                    FontFeature.tabularFigures(),
                                  ],
                                ),
                              ),
                            ),
                          ],
                          const SizedBox(width: 6),
                          PolyMinimalIcon(
                            PolyIconKind.chevronRight,
                            size: 16,
                            color: ink3,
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
      ],
    );

    return Scaffold(
      backgroundColor: bg,
      appBar: AppBar(
        backgroundColor: bg,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        title: Text(
          tr('Настройка Моей волны'),
          style: TextStyle(
            fontSize: 17.5,
            fontWeight: FontWeight.w800,
            letterSpacing: -0.3,
            color: ink,
          ),
        ),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(1),
          child: Container(height: 1, color: hairlineSub),
        ),
        actions: [
          AnimatedBuilder(
            animation: Listenable.merge([waveMood, waveCharacter]),
            builder: (context, _) {
              if (waveMood.value == 0 && waveCharacter.value == 0) {
                return const SizedBox.shrink();
              }
              return TextButton(
                onPressed: () async {
                  if (!await showPolyConfirmDialog(
                    context,
                    title: tr('Сбросить настройки волны?'),
                    message: tr(
                      'Настроение и характер «Моей волны» вернутся к значениям по умолчанию.',
                    ),
                    isDanger: false,
                  )) {
                    return;
                  }
                  tick();
                  setWaveMood(0);
                  setWaveCharacter(0);
                },
                child: Text(
                  tr('Сбросить'),
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: ink2,
                  ),
                ),
              );
            },
          ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          const Positioned(
            top: 0,
            right: 0,
            child: FlowHalftoneCornerAccent(width: 176, height: 104),
          ),
          w >= 680
              ? Align(
                  alignment: Alignment.topCenter,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 680),
                    child: content,
                  ),
                )
              : content,
        ],
      ),
    );
  }
}

void _showBansDialog(BuildContext context) {
  final flow = isFlowSurfacePreset();
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
  final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
  showDialog<void>(
    context: context,
    builder: (dc) => AlertDialog(
      backgroundColor: flow ? bg : null,
      surfaceTintColor: flow ? Colors.transparent : null,
      shape: flow
          ? RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(18),
              side: BorderSide(color: ink.withValues(alpha: 0.14)),
            )
          : null,
      scrollable: true,
      title: Text(tr('Скрытые исполнители')),
      content: SizedBox(
        width: 340,
        child: ValueListenableBuilder<List<WaveBanEntry>>(
          valueListenable: waveBans,
          builder: (_, bans, _) {
            if (bans.isEmpty) return Text(tr('Список пуст'));
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (final b in bans)
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: Text(b.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                    trailing: TextButton(
                      onPressed: () => unbanWaveArtist(b.ak, artist: b.name),
                      child: Text(tr('Вернуть')),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(dc), child: Text(tr('Закрыть'))),
      ],
    ),
  );
}
