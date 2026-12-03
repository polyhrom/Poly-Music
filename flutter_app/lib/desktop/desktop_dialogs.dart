import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart'
    show AndroidEqualizer, AndroidEqualizerBand, AndroidEqualizerParameters;

import '../art.dart' show artImage;
import '../audio.dart' show PolyAudioHandler;
import '../confirm_dialog.dart' show showPolyConfirmDialog;
import '../i18n.dart' show tr;
import '../library_page.dart' show playlistsVersion, tracksWord;
import '../main.dart' show audio;
import '../settings_page.dart' show tick;
import '../smart_wave.dart'
    show
        WaveBanEntry,
        refreshWaveState,
        setWaveCharacter,
        setWaveDurationFilter,
        setWaveMood,
        setWaveShowStreak,
        smartWave,
        unbanWaveArtist,
        waveBans,
        waveCharacter,
        waveDurationFilter,
        waveListenedCount,
        waveMood,
        waveShowStreak,
        waveStreak,
        waveWarm;
import '../src/rust/api/core.dart' show Track;
import '../src/rust/api/library.dart'
    show PlaylistInfo, addTracksToPlaylist, createPlaylist, playlists;
import '../sync.dart' show scheduleSync;
import '../tile_order.dart' show TileOrder;
import '../wave_sheet.dart' show StreakFireIcon, waveCharLabel, waveMoodLabel;
import 'desktop_motion.dart' show DesktopSegGlider;
import 'desktop_theme_tokens.dart' show DesktopTokens;

PolyAudioHandler? _safeAudio() {
  try {
    return audio;
  } catch (_) {
    return null;
  }
}

/// Solid Material 3 dark container [ThemeData] override for desktop dialogs
/// so cards, fields, chips, and list tiles stay 100% opaque under `glassTheme`.
ThemeData desktopSolidDialogTheme(BuildContext context) {
  final base = Theme.of(context);
  final cs = base.colorScheme;
  final sLowest = DesktopTokens.solidSurfaceLowest(context);
  final sLow = DesktopTokens.solidSurfaceLow(context);
  final sMid = DesktopTokens.solidSurface(context);
  final sHigh = DesktopTokens.solidSurfaceHigh(context);
  final sHighest = DesktopTokens.solidSurfaceHighest(context);
  return base.copyWith(
    colorScheme: cs.copyWith(
      surface: DesktopTokens.dialogSurface(context),
      surfaceContainerLowest: sLowest,
      surfaceContainerLow: sLow,
      surfaceContainer: sMid,
      surfaceContainerHigh: sHigh,
      surfaceContainerHighest: sHighest,
      primaryContainer: cs.primaryContainer.withValues(alpha: 1.0),
      secondaryContainer: cs.secondaryContainer.withValues(alpha: 1.0),
      tertiaryContainer: cs.tertiaryContainer.withValues(alpha: 1.0),
      errorContainer: cs.errorContainer.withValues(alpha: 1.0),
      outlineVariant: cs.outlineVariant.withValues(alpha: 1.0),
    ),
    cardTheme: base.cardTheme.copyWith(
      color: sMid,
      elevation: 0,
    ),
    dialogTheme: base.dialogTheme.copyWith(
      backgroundColor: DesktopTokens.dialogSurface(context),
      surfaceTintColor: Colors.transparent,
    ),
  );
}

class _DesktopDialogFrame extends StatelessWidget {
  const _DesktopDialogFrame({
    required this.maxWidth,
    this.maxHeight,
    required this.child,
  });

  final double maxWidth;
  final double? maxHeight;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final screen = MediaQuery.sizeOf(context);
    final maxH = maxHeight;
    final effectiveMaxH =
        maxH != null ? math.min(maxH, screen.height - 40) : screen.height - 40;
    return Theme(
      data: desktopSolidDialogTheme(context),
      child: Dialog(
        backgroundColor: DesktopTokens.dialogSurface(context),
        surfaceTintColor: Colors.transparent,
        insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
        shape: DesktopTokens.dialogShape(context),
        clipBehavior: Clip.antiAlias,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: math.min(maxWidth, math.max(280, screen.width - 48)),
            maxHeight: math.max(220, effectiveMaxH),
          ),
          child: child,
        ),
      ),
    );
  }
}

// ───────────────────────── Wave Settings Dialog (D.wave) ─────────────────────────

const _desktopWaveMoods = <(int, String, IconData, String, Color)>[
  (
    0,
    'Любое',
    Icons.auto_awesome_rounded,
    'Подстраивается под момент и ваши лайки',
    Color(0xFFCBBEFF),
  ),
  (
    1,
    'Грустное',
    Icons.water_drop_rounded,
    'Меланхолия, мягкий вокал и неспешный темп',
    Color(0xFF8EC5FF),
  ),
  (
    2,
    'Бодрое',
    Icons.bolt_rounded,
    'Высокий темп, энергия и плотный ритм',
    Color(0xFFFFB95C),
  ),
  (
    3,
    'Спокойное',
    Icons.spa_rounded,
    'Тёплый фон для работы, чтения и отдыха',
    Color(0xFF7FDCA4),
  ),
  (
    4,
    'Мрачное',
    Icons.dark_mode_rounded,
    'Глубокий бас, ночная атмосфера и дарквейв',
    Color(0xFFC7A4FF),
  ),
];

const _desktopWaveChars = <(int, String, IconData, String, Color)>[
  (
    0,
    'Всё',
    Icons.all_inclusive_rounded,
    'Баланс любимых хитов и свежих находок',
    Color(0xFFCBBEFF),
  ),
  (
    1,
    'Любимое',
    Icons.favorite_rounded,
    'Знакомые треки и близкие вам артисты',
    Color(0xFFFF85A8),
  ),
  (
    2,
    'Незнакомое',
    Icons.explore_rounded,
    'Новые имена и редкие релизы под ваш вкус',
    Color(0xFF7FDCA4),
  ),
  (
    3,
    'Популярное',
    Icons.trending_up_rounded,
    'Главные хиты и тренды в вашем жанре',
    Color(0xFFFFB95C),
  ),
];

/// Centered Material 3 Desktop dialog for configuring «Моя волна» (`D.wave`).
Future<void> showDesktopWaveDialog(
  BuildContext context, {
  VoidCallback? onChanged,
}) async {
  try {
    unawaited(refreshWaveState());
  } catch (_) {}
  final initMood = waveMood.value;
  final initChar = waveCharacter.value;
  final initDur = waveDurationFilter.value;

  await showDialog<void>(
    context: context,
    builder: (_) => const _DesktopWaveDialog(),
  );

  if (waveMood.value != initMood ||
      waveCharacter.value != initChar ||
      waveDurationFilter.value != initDur) {
    onChanged?.call();
    final handler = _safeAudio();
    if (handler != null && handler.isWave) {
      unawaited(handler.rebuildWaveQueue(smartWave).catchError((_) {}));
    }
  }
}

class _DesktopWaveDialog extends StatefulWidget {
  const _DesktopWaveDialog();

  @override
  State<_DesktopWaveDialog> createState() => _DesktopWaveDialogState();
}

class _DesktopWaveDialogState extends State<_DesktopWaveDialog> {
  bool _startingWave = false;

  Future<void> _startWaveAndClose() async {
    if (_startingWave) return;
    tick();
    setState(() => _startingWave = true);
    final nav = Navigator.of(context);
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final handler = _safeAudio();
      if (handler != null) {
        final list = await smartWave();
        if (list.isNotEmpty) {
          await handler.playList(list, 0, more: smartWave, wave: true);
        }
      }
      if (mounted) nav.pop();
    } catch (_) {
      if (mounted) {
        setState(() => _startingWave = false);
        messenger?.showSnackBar(
          SnackBar(content: Text(tr('Не удалось собрать волну — проверь интернет'))),
        );
      }
    }
  }

  Future<void> _resetFilters() async {
    tick();
    await setWaveMood(0);
    await setWaveCharacter(0);
  }

  Future<void> _openBansDialog() async {
    tick();
    await showDialog<void>(
      context: context,
      builder: (dc) => _DesktopDialogFrame(
        maxWidth: 440,
        maxHeight: 460,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(22, 18, 22, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      tr('Скрытые исполнители'),
                      style: Theme.of(dc).textTheme.titleLarge?.copyWith(
                            fontWeight: FontWeight.w800,
                          ),
                    ),
                  ),
                  IconButton(
                    tooltip: tr('Закрыть'),
                    onPressed: () => Navigator.of(dc).pop(),
                    icon: const Icon(Icons.close_rounded, size: 20),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Flexible(
                child: ValueListenableBuilder<List<WaveBanEntry>>(
                  valueListenable: waveBans,
                  builder: (ctx, bans, _) {
                    if (bans.isEmpty) {
                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 28),
                        child: Text(
                          tr('Список пуст — в Моей волне разрешены все артисты'),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: Theme.of(ctx).colorScheme.onSurfaceVariant,
                          ),
                        ),
                      );
                    }
                    return ListView.separated(
                      shrinkWrap: true,
                      itemCount: bans.length,
                      separatorBuilder: (_, _) => const SizedBox(height: 4),
                      itemBuilder: (ctx, i) {
                        final b = bans[i];
                        return ListTile(
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                          leading: const Icon(Icons.person_off_rounded, size: 20),
                          title: Text(
                            b.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontWeight: FontWeight.w600),
                          ),
                          trailing: TextButton(
                            onPressed: () =>
                                unbanWaveArtist(b.ak, artist: b.name),
                            child: Text(tr('Вернуть')),
                          ),
                        );
                      },
                    );
                  },
                ),
              ),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () => Navigator.of(dc).pop(),
                  child: Text(tr('Закрыть')),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final listenable = Listenable.merge([
      waveMood,
      waveCharacter,
      waveDurationFilter,
      waveShowStreak,
      waveWarm,
      waveListenedCount,
      waveStreak,
      waveBans,
    ]);

    return _DesktopDialogFrame(
      maxWidth: 680,
      maxHeight: 720,
      child: AnimatedBuilder(
        animation: listenable,
        builder: (context, _) {
          final moodCur = waveMood.value;
          final charCur = waveCharacter.value;
          final durOn = waveDurationFilter.value;
          final streakOn = waveShowStreak.value;
          final st = waveStreak.value;
          final listened = waveListenedCount.value;
          final unlocked = waveWarm.value || listened >= 30;
          final bans = waveBans.value;
          final hasCustom = moodCur != 0 || charCur != 0;
          final streakPart =
              (streakOn && st.streak > 0) ? ' · ${tr('серия')} ${st.streak}' : '';
          final summaryLine =
              '${tr(waveMoodLabel(moodCur))} · ${tr(waveCharLabel(charCur))}$streakPart';

          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 18, 16, 12),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        tr('Моя волна'),
                        style: Theme.of(context).textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.w800,
                              letterSpacing: -0.2,
                            ),
                      ),
                    ),
                    IconButton(
                      tooltip: tr('Закрыть'),
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.close_rounded, size: 20),
                    ),
                  ],
                ),
              ),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 22),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _buildTopBanner(cs, summaryLine, hasCustom),
                      const SizedBox(height: 18),
                      _sectionLabel(cs, tr('Настроение')),
                      const SizedBox(height: 8),
                      _buildMoodGrid(cs, moodCur),
                      const SizedBox(height: 18),
                      _sectionLabel(cs, tr('Характер потока')),
                      const SizedBox(height: 8),
                      _buildCharGrid(cs, charCur, unlocked, listened),
                      if (!unlocked) ...[
                        const SizedBox(height: 10),
                        _buildUnlockHint(cs, listened),
                      ],
                      const SizedBox(height: 18),
                      _sectionLabel(cs, tr('Параметры волны')),
                      const SizedBox(height: 8),
                      _buildWaveParamsPanel(cs, streakOn, durOn, bans),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _sectionLabel(ColorScheme cs, String text) => Padding(
        padding: const EdgeInsets.only(left: 4),
        child: Text(
          text.toUpperCase(),
          style: TextStyle(
            fontSize: 11.5,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.9,
            color: cs.primary,
          ),
        ),
      );

  Widget _buildTopBanner(
    ColorScheme cs,
    String summaryLine,
    bool hasCustom,
  ) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(
        color: DesktopTokens.s2,
        borderRadius: BorderRadius.circular(22),
      ),
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: cs.primaryContainer,
              borderRadius: BorderRadius.circular(14),
            ),
            alignment: Alignment.center,
            child: Icon(
              Icons.waves_rounded,
              size: 24,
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
                  style: const TextStyle(
                    fontSize: 15.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  summaryLine,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
                ),
              ],
            ),
          ),
          if (hasCustom) ...[
            IconButton.filledTonal(
              tooltip: tr('Сбросить фильтры волны'),
              onPressed: _resetFilters,
              icon: const Icon(Icons.restart_alt_rounded, size: 20),
            ),
            const SizedBox(width: 8),
          ],
          IconButton.filled(
            tooltip: tr('Запустить Мою волну'),
            onPressed: _startingWave ? null : _startWaveAndClose,
            icon: _startingWave
                ? SizedBox.square(
                    dimension: 18,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: cs.onPrimary,
                    ),
                  )
                : const Icon(Icons.play_arrow_rounded, size: 24),
          ),
        ],
      ),
    );
  }

  Widget _buildMoodGrid(ColorScheme cs, int moodCur) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        final cols = w >= 540 ? 3 : 2;
        const gap = 10.0;
        final itemW = (w - gap * (cols - 1)) / cols;
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children: [
            for (final item in _desktopWaveMoods)
              SizedBox(
                width: itemW,
                child: _WaveChoiceCard(
                  title: tr(item.$2),
                  subtitle: tr(item.$4),
                  icon: item.$3,
                  accent: item.$5,
                  selected: moodCur == item.$1,
                  locked: false,
                  onTap: () {
                    tick();
                    setWaveMood(item.$1);
                  },
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildCharGrid(
    ColorScheme cs,
    int charCur,
    bool unlocked,
    int listened,
  ) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        const cols = 2;
        const gap = 10.0;
        final itemW = (w - gap * (cols - 1)) / cols;
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children: [
            for (final item in _desktopWaveChars)
              Builder(
                builder: (context) {
                  final locked = !unlocked && item.$1 != 0;
                  final sub = locked
                      ? tr('{n} из 30 треков')
                          .replaceAll('{n}', '${listened.clamp(0, 30)}')
                      : tr(item.$4);
                  return SizedBox(
                    width: itemW,
                    child: _WaveChoiceCard(
                      title: tr(item.$2),
                      subtitle: sub,
                      icon: locked ? Icons.lock_rounded : item.$3,
                      accent: item.$5,
                      selected: !locked && charCur == item.$1,
                      locked: locked,
                      onTap: locked
                          ? null
                          : () {
                              tick();
                              setWaveCharacter(item.$1);
                            },
                    ),
                  );
                },
              ),
          ],
        );
      },
    );
  }

  Widget _buildUnlockHint(ColorScheme cs, int listened) {
    final rem = math.max(1, 30 - listened);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: DesktopTokens.s2,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        children: [
          Icon(Icons.model_training_rounded, size: 18, color: cs.primary),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              tr('Послушайте ещё {n} треков, чтобы открыть выбор характера потока')
                  .replaceAll('{n}', '$rem'),
              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            '${listened.clamp(0, 30)}/30',
            style: TextStyle(
              fontWeight: FontWeight.w800,
              color: cs.onSurface,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildWaveParamsPanel(
    ColorScheme cs,
    bool streakOn,
    bool durOn,
    List<WaveBanEntry> bans,
  ) {
    final banSub = bans.isEmpty
        ? tr('Исполнители, которых волна пропускает')
        : tr('Скрыто исполнителей: {n}').replaceAll('{n}', '${bans.length}');
    return Container(
      decoration: BoxDecoration(
        color: DesktopTokens.s2,
        borderRadius: BorderRadius.circular(22),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SwitchListTile(
            tileColor: Colors.transparent,
            secondary: Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: cs.secondaryContainer.withValues(alpha: 0.65),
                borderRadius: BorderRadius.circular(12),
              ),
              alignment: Alignment.center,
              child: const StreakFireIcon(size: 20),
            ),
            title: Text(
              tr('Огонёк треков подряд'),
              style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600),
            ),
            subtitle: Text(
              tr('Показывать счётчик серии без пропусков на Моей волне'),
              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
            ),
            value: streakOn,
            onChanged: (nv) {
              tick();
              setWaveShowStreak(nv);
            },
          ),
          Divider(
            height: 1,
            thickness: 1,
            indent: 70,
            endIndent: 18,
            color: Colors.white.withValues(alpha: 0.06),
          ),
          SwitchListTile(
            tileColor: Colors.transparent,
            secondary: _dialogIconBadge(cs, Icons.timelapse_rounded),
            title: Text(
              tr('Фильтр длительности'),
              style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600),
            ),
            subtitle: Text(
              tr('Исключать короткие отрывки и длинные миксы'),
              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
            ),
            value: durOn,
            onChanged: (nv) {
              tick();
              setWaveDurationFilter(nv);
            },
          ),
          Divider(
            height: 1,
            thickness: 1,
            indent: 70,
            endIndent: 18,
            color: Colors.white.withValues(alpha: 0.06),
          ),
          ListTile(
            tileColor: Colors.transparent,
            leading: _dialogIconBadge(cs, Icons.person_off_rounded),
            title: Text(
              tr('Скрытые исполнители'),
              style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600),
            ),
            subtitle: Text(
              banSub,
              style: TextStyle(fontSize: 12.5, color: cs.onSurfaceVariant),
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (bans.isNotEmpty) ...[
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                    decoration: BoxDecoration(
                      color: DesktopTokens.s3,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      '${bans.length}',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                Icon(Icons.chevron_right_rounded, color: cs.onSurfaceVariant),
              ],
            ),
            onTap: _openBansDialog,
          ),
        ],
      ),
    );
  }
}

class _WaveChoiceCard extends StatelessWidget {
  const _WaveChoiceCard({
    required this.title,
    required this.subtitle,
    required this.icon,
    required this.accent,
    required this.selected,
    required this.locked,
    required this.onTap,
  });

  final String title;
  final String subtitle;
  final IconData icon;
  final Color accent;
  final bool selected;
  final bool locked;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bg = selected
        ? cs.primaryContainer
        : DesktopTokens.solidSurfaceLow(context);
    final fg = selected ? cs.onPrimaryContainer : cs.onSurface;
    final subFg = selected
        ? cs.onPrimaryContainer.withValues(alpha: 0.84)
        : cs.onSurfaceVariant;
    final iconBg = selected
        ? accent.withValues(alpha: 0.24)
        : accent.withValues(alpha: 0.14);

    return Opacity(
      opacity: locked ? 0.50 : 1.0,
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(20),
          child: Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(20),
              border: Border.all(
                color: selected
                    ? cs.primary
                    : Colors.white.withValues(alpha: 0.07),
                width: selected ? 1.5 : 1.0,
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color: iconBg,
                        borderRadius: BorderRadius.circular(11),
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        icon,
                        size: 20,
                        color: selected ? cs.primary : accent,
                      ),
                    ),
                    const Spacer(),
                    AnimatedOpacity(
                      opacity: selected ? 1.0 : 0.0,
                      duration: const Duration(milliseconds: 140),
                      child: Container(
                        width: 22,
                        height: 22,
                        decoration: BoxDecoration(
                          color: cs.primary,
                          shape: BoxShape.circle,
                        ),
                        alignment: Alignment.center,
                        child: Icon(
                          Icons.check_rounded,
                          size: 14,
                          color: cs.onPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                    color: fg,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    height: 1.3,
                    color: subFg,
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

// ───────────────────────── Equalizer Dialog (D.eq) ─────────────────────────

const _eqFreqs = <double>[60.0, 150.0, 400.0, 1000.0, 2400.0, 6000.0, 15000.0];
const _eqPresets = <String, List<double>>{
  'Без эффектов': [0, 0, 0, 0, 0, 0, 0],
  'Бас': [6, 5, 3, 0, -2, -3, -4],
  'Вокал': [-2, 0, 3, 5, 4, 1, -1],
  'Высокие': [-3, -2, 0, 2, 4, 6, 7],
  'Рок': [5, 3, -1, -2, 1, 4, 5],
  'Электроника': [4, 2, -2, -3, 2, 3, 4],
};

double _interpolatePresetGain(List<double> g, double hz) {
  if (hz <= _eqFreqs.first) return g.first;
  if (hz >= _eqFreqs.last) return g.last;
  for (var i = 0; i < _eqFreqs.length - 1; i++) {
    final a = _eqFreqs[i];
    final b = _eqFreqs[i + 1];
    if (hz <= b) {
      final k = (math.log(hz) - math.log(a)) / (math.log(b) - math.log(a));
      return g[i] + (g[i + 1] - g[i]) * k;
    }
  }
  return 0.0;
}

/// Centered Material 3 Desktop dialog for the equalizer (`D.eq`).
Future<void> showDesktopEqualizerDialog(BuildContext context) async {
  AndroidEqualizer? eq;
  AndroidEqualizerParameters? params;
  try {
    final handler = _safeAudio();
    if (handler != null) {
      eq = handler.equalizer;
      await eq.setEnabled(true);
      params = await eq.parameters;
    }
  } catch (_) {
    params = null;
  }
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (_) => _DesktopEqualizerDialog(eq: eq, params: params),
  );
}

class _DesktopEqualizerDialog extends StatefulWidget {
  const _DesktopEqualizerDialog({required this.eq, required this.params});

  final AndroidEqualizer? eq;
  final AndroidEqualizerParameters? params;

  @override
  State<_DesktopEqualizerDialog> createState() =>
      _DesktopEqualizerDialogState();
}

class _DesktopEqualizerDialogState extends State<_DesktopEqualizerDialog> {
  String? _activePreset;

  bool _matchesPreset(
    List<AndroidEqualizerBand> bands,
    AndroidEqualizerParameters params,
    List<double> curve,
  ) {
    if (bands.isEmpty) return false;
    for (final b in bands) {
      final target = _interpolatePresetGain(curve, b.centerFrequency)
          .clamp(params.minDecibels, params.maxDecibels);
      if ((b.gain - target).abs() > 0.25) return false;
    }
    return true;
  }

  Future<void> _applyPreset(String name, List<double> curve) async {
    final params = widget.params;
    if (params == null) return;
    tick();
    await widget.eq?.setEnabled(true).catchError((_) {});
    for (final b in params.bands) {
      final g = _interpolatePresetGain(curve, b.centerFrequency)
          .clamp(params.minDecibels, params.maxDecibels);
      await b.setGain(g);
    }
    if (mounted) {
      setState(() => _activePreset = name);
    }
  }

  Future<void> _resetEq() async {
    final params = widget.params;
    if (params == null) return;
    final hasAny = params.bands.any((b) => b.gain.abs() > 0.05);
    if (hasAny) {
      if (!await showPolyConfirmDialog(
        context,
        title: tr('Сбросить эквалайзер?'),
        message: tr('Все полосы эквалайзера вернутся к 0 дБ.'),
        isDanger: false,
      )) {
        return;
      }
    }
    tick();
    for (final b in params.bands) {
      await b.setGain(0.0);
    }
    if (mounted) {
      setState(() => _activePreset = 'Без эффектов');
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final params = widget.params;
    final bands = params?.bands ?? const <AndroidEqualizerBand>[];

    return _DesktopDialogFrame(
      maxWidth: 520,
      maxHeight: 560,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 18, 24, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                _dialogIconBadge(cs, Icons.equalizer_rounded),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    tr('Эквалайзер'),
                    style: Theme.of(context).textTheme.titleLarge?.copyWith(
                          fontWeight: FontWeight.w800,
                        ),
                  ),
                ),
                IconButton(
                  tooltip: tr('Закрыть'),
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
              ],
            ),
            if (params == null || bands.isEmpty) ...[
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 28),
                child: Text(
                  tr('Эквалайзер сейчас недоступен.'),
                  textAlign: TextAlign.center,
                  style: TextStyle(color: cs.onSurfaceVariant),
                ),
              ),
              Align(
                alignment: Alignment.centerRight,
                child: FilledButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text(tr('Закрыть')),
                ),
              ),
            ] else ...[
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final entry in _eqPresets.entries)
                    Builder(
                      builder: (context) {
                        final on = _activePreset == entry.key ||
                            (_activePreset == null &&
                                _matchesPreset(bands, params, entry.value));
                        return ChoiceChip(
                          label: Text(tr(entry.key)),
                          selected: on,
                          showCheckmark: false,
                          onSelected: (_) =>
                              _applyPreset(entry.key, entry.value),
                        );
                      },
                    ),
                ],
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.fromLTRB(12, 16, 12, 14),
                decoration: BoxDecoration(
                  color: DesktopTokens.s2,
                  borderRadius: BorderRadius.circular(22),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: [
                    for (final b in bands)
                      Expanded(
                        child: StreamBuilder<double>(
                          stream: b.gainStream,
                          initialData: b.gain,
                          builder: (context, snap) {
                            final gain = (snap.data ?? b.gain)
                                .clamp(params.minDecibels, params.maxDecibels);
                            final freqText = b.centerFrequency >= 1000
                                ? '${(b.centerFrequency / 1000).round()} ${tr('кГц')}'
                                : '${b.centerFrequency.round()} ${tr('Гц')}';
                            final gainLabel = gain >= 0.05
                                ? '+${gain.toStringAsFixed(1)}'
                                : gain.toStringAsFixed(1);
                            return Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  gainLabel,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w700,
                                    color: gain.abs() > 0.05
                                        ? cs.primary
                                        : cs.onSurfaceVariant,
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                                const SizedBox(height: 6),
                                SizedBox(
                                  height: 158,
                                  child: RotatedBox(
                                    quarterTurns: 3,
                                    child: Slider(
                                      min: params.minDecibels,
                                      max: params.maxDecibels,
                                      value: gain,
                                      onChanged: (v) {
                                        setState(() => _activePreset = null);
                                        unawaited(b.setGain(v));
                                      },
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  freqText,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            );
                          },
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: 18),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _resetEq,
                    child: Text(tr('Сбросить')),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: Text(tr('Готово')),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

// ───────────────────────── Sleep Timer Dialog (D.sleep) ─────────────────────────

/// Centered Material 3 Desktop dialog for the sleep timer (`D.sleep`).
Future<void> showDesktopSleepDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (_) => const _DesktopSleepDialog(),
  );
}

class _DesktopSleepDialog extends StatefulWidget {
  const _DesktopSleepDialog();

  @override
  State<_DesktopSleepDialog> createState() => _DesktopSleepDialogState();
}

class _DesktopSleepDialogState extends State<_DesktopSleepDialog> {
  final TextEditingController _customCtrl = TextEditingController();
  late int _tab;
  String? _customError;

  @override
  void initState() {
    super.initState();
    final after = _safeAudio()?.sleepAfterTracks;
    _tab = (after != null && after > 1) ? 1 : 0;
  }

  @override
  void dispose() {
    _customCtrl.dispose();
    super.dispose();
  }

  void _pickMinutes(int minutes, String label) {
    tick();
    final handler = _safeAudio();
    handler?.setSleepAfterTracks(null);
    handler?.setSleepTimer(Duration(minutes: minutes));
    final messenger = ScaffoldMessenger.maybeOf(context);
    Navigator.of(context).pop();
    messenger?.showSnackBar(
      SnackBar(content: Text('${tr('Таймер сна')}: $label')),
    );
  }

  void _pickTracks(int count, String label) {
    tick();
    final handler = _safeAudio();
    handler?.setSleepTimer(null);
    handler?.setSleepAfterTracks(count);
    final messenger = ScaffoldMessenger.maybeOf(context);
    Navigator.of(context).pop();
    messenger?.showSnackBar(
      SnackBar(content: Text('${tr('Таймер сна')}: $label')),
    );
  }

  void _submitCustomMinutes() {
    final parsed = int.tryParse(_customCtrl.text.trim());
    if (parsed == null || parsed < 1 || parsed > 720) {
      setState(() => _customError = tr('Укажите время от 1 до 720 минут'));
      return;
    }
    _pickMinutes(parsed, '$parsed ${tr('мин')}');
  }

  void _resetTimer() {
    tick();
    final handler = _safeAudio();
    handler?.setSleepTimer(null);
    handler?.setSleepAfterTracks(null);
    setState(() => _customError = null);
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text(tr('Таймер сна сброшен'))),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final handler = _safeAudio();
    final at = handler?.sleepAt;
    final afterTracks = handler?.sleepAfterTracks;
    final left = at?.difference(DateTime.now());
    final active = at != null || afterTracks != null;
    final leftMin = left != null ? (left.inMinutes + 1).clamp(1, 999) : 0;

    String? activeSub;
    if (afterTracks != null) {
      activeSub = afterTracks == 1
          ? tr('Активен: до конца трека')
          : tr('Активен: через {n} трек(а)').replaceAll('{n}', '$afterTracks');
    } else if (left != null) {
      activeSub = tr('Активен: через {n} мин').replaceAll('{n}', '$leftMin');
    }

    final timeRows = <(int, String)>[
      (15, tr('15 минут')),
      (30, tr('30 минут')),
      (45, tr('45 минут')),
      (60, tr('1 час')),
      (90, tr('1,5 часа')),
    ];
    final trackRows = <(int, String)>[
      (1, tr('После текущего трека')),
      (3, tr('Через 3 трека')),
      (5, tr('Через 5 треков')),
    ];

    return _DesktopDialogFrame(
      maxWidth: 480,
      maxHeight: 640,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 20, 24, 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                _dialogIconBadge(cs, Icons.bedtime_rounded),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        tr('Таймер сна'),
                        style: Theme.of(context).textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.w800,
                            ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        activeSub ?? tr('Музыка плавно остановится сама'),
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight:
                              active ? FontWeight.w600 : FontWeight.w400,
                          color: active ? cs.primary : cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                if (active) ...[
                  const SizedBox(width: 8),
                  FilledButton.tonal(
                    style: FilledButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      shape: const StadiumBorder(),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 8,
                      ),
                    ),
                    onPressed: _resetTimer,
                    child: Text(tr('Сбросить')),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 16),
            DesktopSegGlider(
              selectedIndex: _tab,
              count: 2,
              height: 40,
              padding: 4,
              pillColor: cs.primaryContainer,
              backgroundColor: DesktopTokens.s2,
              child: Row(
                children: [
                  _segOption(
                    cs,
                    icon: Icons.schedule_rounded,
                    label: tr('По времени'),
                    selected: _tab == 0,
                    onTap: () {
                      tick();
                      setState(() => _tab = 0);
                    },
                  ),
                  _segOption(
                    cs,
                    icon: Icons.music_note_rounded,
                    label: tr('По трекам'),
                    selected: _tab == 1,
                    onTap: () {
                      tick();
                      setState(() => _tab = 1);
                    },
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Container(
                      decoration: BoxDecoration(
                        color: DesktopTokens.s2,
                        borderRadius: BorderRadius.circular(22),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: _tab == 0
                            ? [
                                for (var i = 0; i < timeRows.length; i++) ...[
                                  if (i > 0) _rowDivider(),
                                  _SleepOptionRow(
                                    icon: Icons.schedule_rounded,
                                    label: timeRows[i].$2,
                                    selected: at != null &&
                                        (leftMin - timeRows[i].$1).abs() <= 1,
                                    onTap: () => _pickMinutes(
                                      timeRows[i].$1,
                                      timeRows[i].$2,
                                    ),
                                  ),
                                ],
                                _rowDivider(),
                                _SleepOptionRow(
                                  icon: Icons.music_note_rounded,
                                  label: tr('До конца текущего трека'),
                                  selected: afterTracks == 1,
                                  onTap: () => _pickTracks(
                                    1,
                                    tr('После текущего трека'),
                                  ),
                                ),
                              ]
                            : [
                                for (var i = 0; i < trackRows.length; i++) ...[
                                  if (i > 0) _rowDivider(),
                                  _SleepOptionRow(
                                    icon: Icons.music_note_rounded,
                                    label: trackRows[i].$2,
                                    selected: afterTracks == trackRows[i].$1,
                                    onTap: () => _pickTracks(
                                      trackRows[i].$1,
                                      trackRows[i].$2,
                                    ),
                                  ),
                                ],
                              ],
                      ),
                    ),
                    if (_tab == 0) ...[
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _customCtrl,
                              keyboardType: TextInputType.number,
                              inputFormatters: [
                                FilteringTextInputFormatter.digitsOnly,
                              ],
                              onChanged: (_) {
                                if (_customError != null) {
                                  setState(() => _customError = null);
                                }
                              },
                              onSubmitted: (_) => _submitCustomMinutes(),
                              decoration: InputDecoration(
                                isDense: true,
                                filled: true,
                                fillColor: DesktopTokens.s1,
                                hintText: tr('Своё время в минутах…'),
                                errorText: _customError,
                                prefixIcon: Icon(
                                  Icons.timer_outlined,
                                  size: 19,
                                  color: cs.onSurfaceVariant,
                                ),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(16),
                                  borderSide: BorderSide.none,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton.tonal(
                            onPressed: _submitCustomMinutes,
                            style: FilledButton.styleFrom(
                              minimumSize: const Size(0, 44),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(16),
                              ),
                            ),
                            child: Text(tr('Задать')),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 14),
            Align(
              alignment: Alignment.centerRight,
              child: TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: Text(tr('Закрыть')),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _rowDivider() => Divider(
        height: 1,
        thickness: 1,
        indent: 16,
        endIndent: 16,
        color: Colors.white.withValues(alpha: 0.06),
      );

  Widget _segOption(
    ColorScheme cs, {
    required IconData icon,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final fg = selected ? cs.onPrimaryContainer : cs.onSurfaceVariant;
    return Expanded(
      child: InkWell(
        borderRadius: BorderRadius.circular(999),
        onTap: onTap,
        child: Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 16, color: fg),
              const SizedBox(width: 6),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SleepOptionRow extends StatelessWidget {
  const _SleepOptionRow({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: selected
          ? cs.primaryContainer.withValues(alpha: 0.55)
          : Colors.transparent,
      child: InkWell(
        onTap: onTap,
        child: SizedBox(
          height: 50,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                Icon(
                  icon,
                  size: 20,
                  color: selected ? cs.primary : cs.onSurfaceVariant,
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14.5,
                      fontWeight: FontWeight.w600,
                      color: selected ? cs.onPrimaryContainer : cs.onSurface,
                    ),
                  ),
                ),
                if (selected)
                  Icon(Icons.check_rounded, size: 18, color: cs.primary),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

// ───────────────────────── Add to Playlist Dialog (D.addpl) ─────────────────────────

/// Centered Material 3 Desktop dialog for adding [tracks] to a playlist (`D.addpl`).
Future<bool> showDesktopAddToPlaylistDialog(
  BuildContext context,
  List<Track> tracks,
) async {
  await TileOrder.instance.load().catchError((_) {});
  final list = await playlists().catchError((_) => <PlaylistInfo>[]);
  if (!context.mounted) return false;
  final added = await showDialog<bool>(
    context: context,
    builder: (_) => _DesktopAddToPlaylistDialog(
      initialPlaylists: list,
      tracks: tracks,
    ),
  );
  return added == true;
}

class _DesktopAddToPlaylistDialog extends StatefulWidget {
  const _DesktopAddToPlaylistDialog({
    required this.initialPlaylists,
    required this.tracks,
  });

  final List<PlaylistInfo> initialPlaylists;
  final List<Track> tracks;

  @override
  State<_DesktopAddToPlaylistDialog> createState() =>
      _DesktopAddToPlaylistDialogState();
}

class _DesktopAddToPlaylistDialogState
    extends State<_DesktopAddToPlaylistDialog> {
  final TextEditingController _searchCtrl = TextEditingController();
  final TextEditingController _newNameCtrl = TextEditingController();
  late final List<PlaylistInfo> _playlists =
      List<PlaylistInfo>.of(widget.initialPlaylists);
  String _query = '';
  bool _creatingNew = false;
  bool _busy = false;

  @override
  void dispose() {
    _searchCtrl.dispose();
    _newNameCtrl.dispose();
    super.dispose();
  }

  Future<void> _addTo(PlaylistInfo p) async {
    if (_busy) return;
    tick();
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.maybeOf(context);
    final nav = Navigator.of(context);
    try {
      if (widget.tracks.isNotEmpty) {
        await addTracksToPlaylist(id: p.id, tracks: widget.tracks);
        playlistsVersion.value++;
        scheduleSync();
      }
      if (mounted) {
        nav.pop(true);
        messenger?.showSnackBar(
          SnackBar(
            content: Text(
              widget.tracks.length <= 1
                  ? tr('Добавлено в «{n}»').replaceAll('{n}', p.name)
                  : tr('{k} → «{n}»')
                      .replaceAll('{k}', tracksWord(widget.tracks.length))
                      .replaceAll('{n}', p.name),
            ),
          ),
        );
      }
    } catch (_) {
      if (mounted) {
        setState(() => _busy = false);
        messenger?.showSnackBar(
          SnackBar(content: Text(tr('Не получилось'))),
        );
      }
    }
  }

  Future<void> _createAndAdd() async {
    final clean = _newNameCtrl.text.trim();
    if (clean.isEmpty || _busy) return;
    tick();
    setState(() => _busy = true);
    final messenger = ScaffoldMessenger.maybeOf(context);
    final nav = Navigator.of(context);
    try {
      final created = await createPlaylist(name: clean);
      if (widget.tracks.isNotEmpty) {
        await addTracksToPlaylist(id: created.id, tracks: widget.tracks);
      }
      playlistsVersion.value++;
      scheduleSync();
      if (mounted) {
        nav.pop(true);
        messenger?.showSnackBar(
          SnackBar(
            content: Text(
              tr('Добавлено в «{n}»').replaceAll('{n}', created.name),
            ),
          ),
        );
      }
    } catch (_) {
      if (mounted) {
        setState(() => _busy = false);
        messenger?.showSnackBar(
          SnackBar(content: Text(tr('Не получилось'))),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;

    if (_creatingNew) {
      return _DesktopDialogFrame(
        maxWidth: 440,
        maxHeight: 280,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 20, 24, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                tr('Новый плейлист'),
                style: Theme.of(context).textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
              ),
              const SizedBox(height: 14),
              TextField(
                controller: _newNameCtrl,
                autofocus: true,
                enabled: !_busy,
                maxLength: 80,
                onSubmitted: (_) => _createAndAdd(),
                decoration: InputDecoration(
                  hintText: tr('Название'),
                  counterText: '',
                  filled: true,
                  fillColor: DesktopTokens.s1,
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(16),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
              const SizedBox(height: 18),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: _busy
                        ? null
                        : () => setState(() => _creatingNew = false),
                    child: Text(tr('Отмена')),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _busy ? null : _createAndAdd,
                    child: Text(tr('Создать')),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    final showSearch = _playlists.length >= 5;
    final qLower = _query.trim().toLowerCase();
    final shown = qLower.isEmpty
        ? _playlists
        : [
            for (final p in _playlists)
              if (p.name.toLowerCase().contains(qLower)) p,
          ];

    return _DesktopDialogFrame(
      maxWidth: 480,
      maxHeight: 580,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(22, 18, 22, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        tr('Добавить в плейлист'),
                        style: Theme.of(context).textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.w800,
                            ),
                      ),
                      if (widget.tracks.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          widget.tracks.length == 1
                              ? widget.tracks.first.title
                              : tracksWord(widget.tracks.length),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                IconButton(
                  tooltip: tr('Закрыть'),
                  onPressed: () => Navigator.of(context).pop(false),
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
              ],
            ),
            if (showSearch) ...[
              const SizedBox(height: 12),
              SizedBox(
                height: 42,
                child: TextField(
                  controller: _searchCtrl,
                  onChanged: (v) => setState(() => _query = v),
                  style: const TextStyle(fontSize: 14),
                  decoration: InputDecoration(
                    isDense: true,
                    hintText: tr('В плейлист…'),
                    hintStyle: TextStyle(
                      fontSize: 14,
                      color: cs.onSurfaceVariant,
                    ),
                    filled: true,
                    fillColor: DesktopTokens.s2,
                    prefixIcon: Icon(
                      Icons.search_rounded,
                      size: 19,
                      color: cs.onSurfaceVariant,
                    ),
                    suffixIcon: _query.isEmpty
                        ? null
                        : IconButton(
                            tooltip: tr('Очистить'),
                            iconSize: 18,
                            onPressed: () {
                              _searchCtrl.clear();
                              setState(() => _query = '');
                            },
                            icon: Icon(
                              Icons.close_rounded,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(999),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 10),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                padding: EdgeInsets.zero,
                children: [
                  ListTile(
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(14),
                    ),
                    tileColor: Colors.transparent,
                    leading: _dialogIconBadge(cs, Icons.add_rounded),
                    title: Text(
                      tr('Новый плейлист'),
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    onTap: _busy
                        ? null
                        : () {
                            tick();
                            setState(() => _creatingNew = true);
                          },
                  ),
                  if (shown.isEmpty && qLower.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 20,
                      ),
                      child: Text(
                        tr('Плейлисты по запросу «{q}» не найдены')
                            .replaceAll('{q}', _query.trim()),
                        textAlign: TextAlign.center,
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                    )
                  else
                    for (final p in shown)
                      ListTile(
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(14),
                        ),
                        tileColor: Colors.transparent,
                        leading: _playlistThumb(cs, p),
                        title: Text(
                          p.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          tracksWord(p.tracks.length),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12.5,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                        onTap: _busy ? null : () => _addTo(p),
                      ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _playlistThumb(ColorScheme cs, PlaylistInfo p) {
    final art = TileOrder.instance.playlistCover(p.id) ??
        (p.tracks.isNotEmpty ? p.tracks.first.artwork : null);
    if (art != null && art.isNotEmpty) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: SizedBox.square(
          dimension: 40,
          child: artImage(art, size: 40),
        ),
      );
    }
    return _dialogIconBadge(cs, Icons.queue_music_rounded);
  }
}

Widget _dialogIconBadge(ColorScheme cs, IconData icon) => Container(
      width: 40,
      height: 40,
      decoration: BoxDecoration(
        color: cs.secondaryContainer.withValues(alpha: 0.65),
        borderRadius: BorderRadius.circular(12),
      ),
      alignment: Alignment.center,
      child: Icon(icon, size: 20, color: cs.onSecondaryContainer),
    );
