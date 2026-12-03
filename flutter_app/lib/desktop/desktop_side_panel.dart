import 'dart:async';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../album_page.dart' show openAlbum;
import '../ambient_pulse.dart' show AmbientPulse;
import '../anim_settings.dart'
    show AnimationQuality, animQuality, isAnimationsOff, isReducedMotion, isSmoothMotion;
import '../art.dart' show artImage;
import '../artist_page.dart' show openArtist, showTrackMenu;
import '../audio.dart' show PolyAudioHandler;
import '../i18n.dart' show decimal, tr;
import '../lyric_hit.dart'
    show
        LyricsData,
        fetchLyricsWithFallback,
        formatLyricsProvider,
        getLyricsOffset,
        lyricsRevision,
        lyricsTrackKey,
        parseLrcContent,
        peekCachedLyrics,
        peekLyricsAlt,
        peekLyricsOffset,
        setLyricsOffset;
import '../main.dart' show audio;
import '../settings_page.dart' show tick;
import '../smart_wave.dart' show smartWave;
import '../src/rust/api/core.dart' show Track, related;
import '../src/rust/api/library.dart' show lyrics;
import 'desktop_motion.dart'
    show DesktopHorizontalTabTransition, DesktopSegGlider;
import 'desktop_theme_tokens.dart';
import 'win_platform_service.dart';

PolyAudioHandler? _safeAudio() {
  try {
    return audio;
  } catch (_) {
    return null;
  }
}

/// Right resizable Desktop Side Panel hosting Queue («Далее»), Live LRC Lyrics
/// («Текст»), and Related tracks («Похожие») matching `#sidetabs` in
/// `server/src/desktop/index.html`.
class DesktopSidePanel extends StatelessWidget {
  const DesktopSidePanel({super.key, required this.nav});

  final DesktopNavController nav;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: nav,
      builder: (context, _) {
        final mode = nav.sideMode == DesktopSideMode.none
            ? nav.lastOpenSideMode
            : nav.sideMode;
        return Material(
          color: Colors.transparent,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 14, 12, 6),
                child: _SideModeSwitch(
                  mode: mode,
                  onSelect: (next) {
                    if (nav.sideMode != next) {
                      tick();
                      nav.setSideMode(next);
                    }
                  },
                ),
              ),
              Expanded(
                child: DesktopHorizontalTabTransition(
                  tabIndex: switch (mode) {
                    DesktopSideMode.lyrics => 1,
                    DesktopSideMode.related => 2,
                    _ => 0,
                  },
                  slidePx: 14.0,
                  child: switch (mode) {
                    DesktopSideMode.lyrics =>
                      const _SideLyricsPane(key: ValueKey('side_lyrics')),
                    DesktopSideMode.related =>
                      const _SideRelatedPane(key: ValueKey('side_related')),
                    _ =>
                      const _SideQueuePane(key: ValueKey('side_queue')),
                  },
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _SideModeSwitch extends StatelessWidget {
  const _SideModeSwitch({required this.mode, required this.onSelect});

  final DesktopSideMode mode;
  final ValueChanged<DesktopSideMode> onSelect;

  int get _selectedIndex => switch (mode) {
        DesktopSideMode.lyrics => 1,
        DesktopSideMode.related => 2,
        _ => 0,
      };

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final glass = DesktopTokens.isGlass();
    return DesktopSegGlider(
      selectedIndex: _selectedIndex,
      count: 3,
      height: 40,
      padding: 3,
      pillColor: cs.primary,
      backgroundColor: glass
          ? Colors.white.withValues(alpha: 0.09)
          : cs.surfaceContainerHigh,
      child: Row(
        children: [
          _TabPill(
            label: tr('Далее'),
            selected: mode == DesktopSideMode.queue ||
                mode == DesktopSideMode.none,
            onTap: () => onSelect(DesktopSideMode.queue),
          ),
          _TabPill(
            label: tr('Текст'),
            selected: mode == DesktopSideMode.lyrics,
            onTap: () => onSelect(DesktopSideMode.lyrics),
          ),
          _TabPill(
            label: tr('Похожие'),
            selected: mode == DesktopSideMode.related,
            onTap: () => onSelect(DesktopSideMode.related),
          ),
        ],
      ),
    );
  }
}

class _TabPill extends StatelessWidget {
  const _TabPill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Expanded(
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(999),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(999),
          hoverColor: selected
              ? Colors.transparent
              : cs.onSurface.withValues(alpha: 0.06),
          child: Center(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6),
              child: AnimatedDefaultTextStyle(
                duration: const Duration(milliseconds: 160),
                curve: Curves.easeOutCubic,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w700,
                  color: selected ? cs.onPrimary : cs.onSurfaceVariant,
                ),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// ───────────────────────────────────────── Queue Tab

class _SideQueuePane extends StatefulWidget {
  const _SideQueuePane({super.key});

  @override
  State<_SideQueuePane> createState() => _SideQueuePaneState();
}

class _SideQueuePaneState extends State<_SideQueuePane> {
  final TextEditingController _filterCtrl = TextEditingController();
  String _query = '';
  bool _startingWave = false;

  @override
  void dispose() {
    _filterCtrl.dispose();
    super.dispose();
  }

  Future<void> _startWave() async {
    if (_startingWave) return;
    setState(() => _startingWave = true);
    try {
      final list = await smartWave();
      if (list.isNotEmpty) {
        await audio.playList(list, 0, more: smartWave, wave: true);
      }
    } catch (_) {
    } finally {
      if (mounted) setState(() => _startingWave = false);
    }
  }

  Future<void> _jumpTo(int index) async {
    tick();
    await audio.player.seek(Duration.zero, index: index);
    if (!audio.player.playing) {
      unawaited(audio.play());
    }
  }

  Future<void> _clearUpcoming() async {
    tick();
    if (audio.room != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('В общей комнате порядок общий'))),
      );
      return;
    }
    await audio.removeUpcomingWhere((_) => true);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final handler = _safeAudio();
    if (handler == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            tr('Очередь пуста'),
            style: TextStyle(
              color: cs.onSurfaceVariant,
              fontSize: 14,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
      );
    }
    return StreamBuilder<List<MediaItem>>(
      stream: handler.queue,
      initialData: handler.queue.valueOrNull,
      builder: (context, _) => StreamBuilder<int?>(
        stream: handler.player.currentIndexStream,
        initialData: handler.player.currentIndex,
        builder: (context, _) => StreamBuilder<PlaybackState>(
          stream: handler.playbackState.distinct(
            (a, b) => a.playing == b.playing && a.queueIndex == b.queueIndex,
          ),
          initialData: handler.playbackState.valueOrNull,
          builder: (context, pbSnap) {
            final playing = pbSnap.data?.playing ?? handler.player.playing;
            final tracks = handler.tracks;
            final curIdx = (handler.player.currentIndex ?? 0)
                .clamp(0, math.max(0, tracks.length - 1))
                .toInt();
            final currentTrack = tracks.isNotEmpty ? tracks[curIdx] : null;

            if (currentTrack == null || tracks.isEmpty) {
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.queue_music_rounded,
                        size: 42,
                        color: cs.outline,
                      ),
                      const SizedBox(height: 10),
                      Text(
                        tr('Очередь пуста'),
                        style: TextStyle(
                          color: cs.onSurfaceVariant,
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 14),
                      FilledButton.tonalIcon(
                        onPressed: _startingWave ? null : _startWave,
                        icon: _startingWave
                            ? const SizedBox.square(
                                dimension: 16,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.play_arrow_rounded, size: 20),
                        label: Text(tr('Моя волна')),
                      ),
                    ],
                  ),
                ),
              );
            }

            final qNorm = _query.trim().toLowerCase();
            final filteredHits = <(int, Track)>[];
            if (qNorm.isNotEmpty) {
              for (var i = 0; i < tracks.length; i++) {
                final t = tracks[i];
                if (t.title.toLowerCase().contains(qNorm) ||
                    t.artist.toLowerCase().contains(qNorm)) {
                  filteredHits.add((i, t));
                }
              }
            }

            final upcomingCount = math.max(0, tracks.length - (curIdx + 1));
            final glass = DesktopTokens.isGlass();

            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
                  child: Container(
                    height: 36,
                    decoration: BoxDecoration(
                      color: glass
                          ? Colors.white.withValues(alpha: 0.08)
                          : cs.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Row(
                      children: [
                        Icon(
                          Icons.search_rounded,
                          size: 17,
                          color: cs.onSurfaceVariant,
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            controller: _filterCtrl,
                            onChanged: (v) => setState(() => _query = v),
                            style: TextStyle(fontSize: 13, color: cs.onSurface),
                            decoration: InputDecoration(
                              isDense: true,
                              border: InputBorder.none,
                              hintText: tr('Поиск по трекам…'),
                              hintStyle: TextStyle(
                                fontSize: 13,
                                color: cs.onSurfaceVariant.withValues(alpha: 0.72),
                              ),
                              contentPadding: EdgeInsets.zero,
                            ),
                          ),
                        ),
                        if (_query.isNotEmpty)
                          GestureDetector(
                            onTap: () {
                              _filterCtrl.clear();
                              setState(() => _query = '');
                            },
                            child: Icon(
                              Icons.close_rounded,
                              size: 16,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
                Expanded(
                  child: qNorm.isNotEmpty
                      ? filteredHits.isEmpty
                          ? Center(
                              child: Padding(
                                padding: const EdgeInsets.all(20),
                                child: Text(
                                  tr('Ничего не найдено'),
                                  style: TextStyle(color: cs.onSurfaceVariant),
                                ),
                              ),
                            )
                          : ListView.builder(
                              padding: const EdgeInsets.fromLTRB(8, 4, 8, 14),
                              itemCount: filteredHits.length + 1,
                              itemBuilder: (context, idx) {
                                if (idx == 0) {
                                  return _SectionLabel(
                                    label:
                                        '${tr('Результаты')} (${filteredHits.length})',
                                  );
                                }
                                final (realIdx, item) = filteredHits[idx - 1];
                                return _QueueTrackTile(
                                  track: item,
                                  active: realIdx == curIdx,
                                  playing: playing,
                                  onTap: () => _jumpTo(realIdx),
                                );
                              },
                            )
                      : ListView.builder(
                          padding: const EdgeInsets.fromLTRB(8, 2, 8, 16),
                          itemCount:
                              3 + (upcomingCount == 0 ? 1 : upcomingCount),
                          itemBuilder: (context, rowIdx) {
                            if (rowIdx == 0) {
                              return _SectionLabel(label: tr('Сейчас играет'));
                            }
                            if (rowIdx == 1) {
                              return _QueueTrackTile(
                                track: currentTrack,
                                active: true,
                                playing: playing,
                                onTap: () => _jumpTo(curIdx),
                              );
                            }
                            if (rowIdx == 2) {
                              return Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  10,
                                  14,
                                  6,
                                  4,
                                ),
                                child: Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        tr('Далее').toUpperCase(),
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          fontSize: 11,
                                          fontWeight: FontWeight.w700,
                                          letterSpacing: 1.0,
                                          color: cs.outline,
                                        ),
                                      ),
                                    ),
                                    ValueListenableBuilder<bool>(
                                      valueListenable: handler.shuffleOn,
                                      builder: (context, shuf, _) => Tooltip(
                                        message: tr('Вперемешку'),
                                        child: InkWell(
                                          borderRadius:
                                              BorderRadius.circular(999),
                                          onTap: () {
                                            tick();
                                            handler.toggleShuffle();
                                          },
                                          child: Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 8,
                                              vertical: 4,
                                            ),
                                            decoration: BoxDecoration(
                                              color: shuf
                                                  ? cs.secondaryContainer
                                                  : Colors.transparent,
                                              borderRadius:
                                                  BorderRadius.circular(999),
                                            ),
                                            child: Icon(
                                              Icons.shuffle_rounded,
                                              size: 16,
                                              color: shuf
                                                  ? cs.onSecondaryContainer
                                                  : cs.primary,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    if (upcomingCount > 0) ...[
                                      const SizedBox(width: 2),
                                      InkWell(
                                        borderRadius:
                                            BorderRadius.circular(999),
                                        onTap: _clearUpcoming,
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 4,
                                          ),
                                          child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(
                                                Icons.delete_sweep_rounded,
                                                size: 16,
                                                color: cs.primary,
                                              ),
                                              const SizedBox(width: 4),
                                              Text(
                                                tr('Очистить'),
                                                style: TextStyle(
                                                  fontSize: 12,
                                                  fontWeight: FontWeight.w600,
                                                  color: cs.primary,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ),
                                    ],
                                  ],
                                ),
                              );
                            }
                            if (upcomingCount == 0) {
                              return Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 12,
                                ),
                                child: Text(
                                  handler.isWave
                                      ? tr('Дальше — Моя волна')
                                      : tr('Очередь закончилась'),
                                  style: TextStyle(
                                    fontSize: 13,
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                              );
                            }
                            final realIdx = curIdx + 1 + (rowIdx - 3);
                            return _QueueTrackTile(
                              track: tracks[realIdx],
                              active: false,
                              playing: playing,
                              onTap: () => _jumpTo(realIdx),
                            );
                          },
                        ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _SectionLabel extends StatelessWidget {
  const _SectionLabel({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 10, 10, 4),
      child: Text(
        label.toUpperCase(),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w700,
          letterSpacing: 1.0,
          color: Theme.of(context).colorScheme.outline,
        ),
      ),
    );
  }
}

class _QueueTrackTile extends StatefulWidget {
  const _QueueTrackTile({
    required this.track,
    required this.active,
    required this.playing,
    required this.onTap,
  });

  final Track track;
  final bool active;
  final bool playing;
  final VoidCallback onTap;

  @override
  State<_QueueTrackTile> createState() => _QueueTrackTileState();
}

class _QueueTrackTileState extends State<_QueueTrackTile> {
  bool _hovered = false;
  bool _titleHovered = false;

  static String _fmtSec(double sec) {
    if (sec <= 0 || !sec.isFinite) return '';
    final total = sec.round();
    return '${total ~/ 60}:${(total % 60).toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = widget.track;
    final durStr = _fmtSec(t.durationSec);
    final bg = widget.active
        ? cs.primaryContainer
        : (_hovered ? DesktopTokens.cardSurface(context) : Colors.transparent);
    final titleColor = widget.active ? cs.onPrimaryContainer : cs.onSurface;
    final subColor = widget.active
        ? cs.onPrimaryContainer.withValues(alpha: 0.80)
        : cs.onSurfaceVariant;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onSecondaryTapDown: (d) => showTrackMenu(context, t),
        child: Material(
          color: bg,
          borderRadius: BorderRadius.circular(16),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: widget.onTap,
            borderRadius: BorderRadius.circular(16),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Row(
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: SizedBox.square(
                      dimension: 42,
                      child: t.artwork != null && t.artwork!.isNotEmpty
                          ? artImage(t.artwork!, size: 42)
                          : ColoredBox(
                              color: cs.surfaceContainerHighest,
                              child: Icon(
                                Icons.music_note_rounded,
                                size: 20,
                                color: cs.onSurfaceVariant,
                              ),
                            ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (widget.active)
                          Tooltip(
                            message: tr('Открыть альбом'),
                            waitDuration: const Duration(milliseconds: 500),
                            child: MouseRegion(
                              cursor: SystemMouseCursors.click,
                              onEnter: (_) =>
                                  setState(() => _titleHovered = true),
                              onExit: (_) =>
                                  setState(() => _titleHovered = false),
                              child: GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () => openAlbum(context, t),
                                child: Text(
                                  t.title,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13.5,
                                    fontWeight: FontWeight.w600,
                                    color: titleColor,
                                    decoration: _titleHovered
                                        ? TextDecoration.underline
                                        : TextDecoration.none,
                                    decorationColor: titleColor,
                                  ),
                                ),
                              ),
                            ),
                          )
                        else
                          Text(
                            t.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                              color: titleColor,
                            ),
                          ),
                        if (t.artist.trim().isNotEmpty)
                          GestureDetector(
                            onTap: () => openArtist(context, t),
                            child: Text(
                              t.artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: subColor,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 6),
                  if (_hovered)
                    IconButton(
                      tooltip: tr('Ещё'),
                      style: IconButton.styleFrom(
                        minimumSize: const Size.square(30),
                        fixedSize: const Size.square(30),
                        padding: EdgeInsets.zero,
                      ),
                      onPressed: () => showTrackMenu(context, t),
                      icon: Icon(
                        Icons.more_horiz_rounded,
                        size: 18,
                        color: subColor,
                      ),
                    )
                  else if (widget.active)
                    _EqualizerPulse(
                      active: widget.playing,
                      color: cs.onPrimaryContainer,
                    )
                  else if (durStr.isNotEmpty)
                    Text(
                      durStr,
                      style: TextStyle(
                        fontSize: 12,
                        color: subColor,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _EqualizerPulse extends StatefulWidget {
  const _EqualizerPulse({required this.active, required this.color});

  final bool active;
  final Color color;

  @override
  State<_EqualizerPulse> createState() => _EqualizerPulseState();
}

class _EqualizerPulseState extends State<_EqualizerPulse> {
  final ValueNotifier<double> _phase = ValueNotifier<double>(0.0);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(covariant _EqualizerPulse oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  void _onPulse() {
    if (!mounted || !widget.active) return;
    _phase.value = (_phase.value + AmbientPulse.instance.lastDtSec / 1.1) % 1.0;
  }

  void _sync() {
    final active = widget.active &&
        !AmbientPulse.isWidgetTest &&
        !MediaQuery.disableAnimationsOf(context) &&
        TickerMode.valuesOf(context).enabled;
    if (!active) {
      AmbientPulse.instance.unsubscribe(_onPulse);
    } else {
      AmbientPulse.instance.subscribe(_onPulse, highRate: false);
    }
  }

  @override
  void dispose() {
    AmbientPulse.instance.unsubscribe(_onPulse);
    _phase.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      key: ValueKey<String>(widget.active ? 'queue_eq_active' : 'queue_eq_paused'),
      child: SizedBox(
        width: 16,
        height: 14,
        child: CustomPaint(
          painter: _EqualizerBarsPainter(
            active: widget.active,
            color: widget.color,
            phaseNotifier: _phase,
          ),
        ),
      ),
    );
  }
}

class _EqualizerBarsPainter extends CustomPainter {
  const _EqualizerBarsPainter({
    required this.active,
    required this.color,
    required this.phaseNotifier,
  }) : super(repaint: phaseNotifier);

  final bool active;
  final Color color;
  final ValueNotifier<double> phaseNotifier;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill;
    final t = active ? phaseNotifier.value * 2 * math.pi : 0.0;
    const barW = 3.0;
    final gap = (size.width - barW * 3) / 2;
    for (var i = 0; i < 3; i++) {
      final h = active ? (4.0 + 9.0 * (0.5 + 0.5 * math.sin(t + i * 1.4))) : 5.0;
      final x = i * (barW + gap);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x, size.height - h, barW, h),
          const Radius.circular(1.5),
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _EqualizerBarsPainter oldDelegate) =>
      oldDelegate.active != active ||
      oldDelegate.color != color ||
      oldDelegate.phaseNotifier != phaseNotifier;
}

// ───────────────────────────────────────── Related Tab («Похожие»)

class _SideRelatedPane extends StatefulWidget {
  const _SideRelatedPane({super.key});

  @override
  State<_SideRelatedPane> createState() => _SideRelatedPaneState();
}

class _SideRelatedPaneState extends State<_SideRelatedPane> {
  static final Map<String, List<Track>> _cache = <String, List<Track>>{};

  StreamSubscription<MediaItem?>? _itemSub;
  String? _activeKey;
  Track? _seedTrack;
  List<Track> _tracks = const <Track>[];
  bool _loading = false;
  bool _error = false;

  @override
  void initState() {
    super.initState();
    final handler = _safeAudio();
    _syncSeed(handler?.current);
    _itemSub = handler?.mediaItem.listen((_) {
      if (!mounted) return;
      _syncSeed(handler.current);
    });
  }

  @override
  void dispose() {
    _itemSub?.cancel();
    super.dispose();
  }

  void _syncSeed(Track? track) {
    if (track == null) {
      if (_activeKey != null || _tracks.isNotEmpty) {
        setState(() {
          _activeKey = null;
          _seedTrack = null;
          _tracks = const <Track>[];
          _loading = false;
          _error = false;
        });
      }
      return;
    }
    final key = '${track.source}:${track.id}';
    if (_activeKey == key && (_loading || _tracks.isNotEmpty)) return;
    _seedTrack = track;
    _activeKey = key;
    final cached = _cache[key];
    if (cached != null) {
      setState(() {
        _tracks = cached;
        _loading = false;
        _error = false;
      });
      return;
    }
    unawaited(_fetch(key, track));
  }

  Future<void> _fetch(String key, Track track, {bool force = false}) async {
    if (!force && _loading && _activeKey == key) return;
    setState(() {
      _loading = true;
      _error = false;
    });
    try {
      final list = await related(source: track.source, id: track.id);
      if (_cache.length > 36) {
        _cache.remove(_cache.keys.first);
      }
      _cache[key] = list;
      if (!mounted || _activeKey != key) return;
      setState(() {
        _tracks = list;
        _loading = false;
        _error = false;
      });
    } catch (_) {
      if (!mounted || _activeKey != key) return;
      setState(() {
        _loading = false;
        _error = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final seed = _seedTrack;
    if (seed == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            tr('Включи любой трек, чтобы увидеть похожие'),
            textAlign: TextAlign.center,
            style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13.5),
          ),
        ),
      );
    }
    if (_loading) {
      return const Center(
        child: SizedBox.square(
          dimension: 24,
          child: CircularProgressIndicator(strokeWidth: 2.2),
        ),
      );
    }
    if (_error) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                tr('Не удалось подобрать похожие треки'),
                textAlign: TextAlign.center,
                style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13.5),
              ),
              const SizedBox(height: 12),
              FilledButton.tonal(
                onPressed: () {
                  final k = _activeKey;
                  if (k != null) unawaited(_fetch(k, seed, force: true));
                },
                child: Text(tr('Повторить')),
              ),
            ],
          ),
        ),
      );
    }
    if (_tracks.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            tr('Похожие треки не найдены'),
            textAlign: TextAlign.center,
            style: TextStyle(color: cs.onSurfaceVariant, fontSize: 13.5),
          ),
        ),
      );
    }

    final handler = _safeAudio();
    final curKey = '${seed.source}:${seed.id}';
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(8, 4, 8, 24),
      itemCount: _tracks.length + 1,
      itemBuilder: (context, idx) {
        if (idx == 0) {
          return _SectionLabel(label: tr('Похожее на «{t}»').replaceAll('{t}', seed.title));
        }
        final i = idx - 1;
        final t = _tracks[i];
        final active = '${t.source}:${t.id}' == curKey;
        return _QueueTrackTile(
          track: t,
          active: active,
          playing: active && (handler?.player.playing ?? false),
          onTap: () {
            tick();
            if (handler != null) {
              unawaited(handler.playList(_tracks, i));
            }
          },
        );
      },
    );
  }
}

// ───────────────────────────────────────── Lyrics Tab & Shared Live LRC View

class _SideLyricsPane extends StatelessWidget {
  const _SideLyricsPane({super.key});

  @override
  Widget build(BuildContext context) {
    final handler = _safeAudio();
    if (handler == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(
            tr('Включи любой трек, чтобы увидеть текст'),
            textAlign: TextAlign.center,
            style: TextStyle(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }
    return StreamBuilder<MediaItem?>(
      stream: handler.mediaItem,
      initialData: handler.mediaItem.valueOrNull,
      builder: (context, _) {
        final t = handler.current;
        if (t == null) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Text(
                tr('Включи любой трек, чтобы увидеть текст'),
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          );
        }
        return DesktopLyricsView(
          key: ValueKey('side_lyr_${lyricsTrackKey(t)}'),
          track: t,
          immersive: false,
        );
      },
    );
  }
}

/// Interactive live LRC lyrics view shared between [DesktopSidePanel] and
/// [DesktopFullscreenPlayer] (`np4`).
///
/// Fetches lyrics via [fetchLyricsWithFallback] (with direct Rust FFI [lyrics]
/// fallback), parses `[mm:ss.xx]` timestamps if plain contains raw LRC tags,
/// smoothly auto-scrolls via [ScrollController.animateTo] synced to
/// `audio.player.positionStream`, softly blurs/dims inactive lines, and seeks
/// on line tap.
class DesktopLyricsView extends StatefulWidget {
  const DesktopLyricsView({
    super.key,
    required this.track,
    this.immersive = false,
    this.stage = false,
  });

  final Track track;
  final bool immersive;
  final bool stage;

  @override
  State<DesktopLyricsView> createState() => _DesktopLyricsViewState();
}

class _DesktopLyricsViewState extends State<DesktopLyricsView> {
  final ScrollController _scrollCtrl = ScrollController();
  final Map<int, GlobalKey> _lineKeys = <int, GlobalKey>{};

  late String _trackKey;
  LyricsData? _data;
  String? _sourceLabel;
  bool _loading = true;
  bool _refreshing = false;
  bool _hasError = false;
  int _alt = 0;
  double _offsetSec = 0.0;

  StreamSubscription<Duration>? _posSub;
  int _curIdx = -1;
  int? _hoveredLine;
  DateTime _userScrolledAt = DateTime.fromMillisecondsSinceEpoch(0);

  GlobalKey _keyFor(int i) => _lineKeys.putIfAbsent(i, () => GlobalKey());

  int _computeSyncedIndex(Duration pos) {
    final l = _data;
    if (l == null || l.synced.isEmpty) return -1;
    final effectiveSec = pos.inMilliseconds / 1000.0 + 0.22 - _offsetSec;
    var cur = -1;
    for (var i = 0; i < l.synced.length; i++) {
      if (l.synced[i].timeSec <= effectiveSec) cur = i;
    }
    return cur;
  }

  void _onPosition(Duration pos) {
    final win = WinPlatformService.instance;
    if (!mounted || !win.isWindowVisible) {
      return;
    }
    final next = _computeSyncedIndex(pos);
    if (next == _curIdx) return;
    final wasInit = _curIdx < 0;
    setState(() => _curIdx = next);
    if (next >= 0 &&
        (wasInit ||
            DateTime.now().difference(_userScrolledAt) >
                const Duration(seconds: 4))) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _scrollToLine(next, instant: wasInit || !win.windowFocused.value);
      });
    }
  }

  void _syncCurIdx({bool instantScrollIfInit = true}) {
    final prev = _curIdx;
    final pos = _safeAudio()?.player.position ?? Duration.zero;
    final next = _computeSyncedIndex(pos);
    _curIdx = next;
    if (next >= 0 && prev < 0 && instantScrollIfInit) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _scrollToLine(next, instant: true);
      });
    }
  }

  @override
  void initState() {
    super.initState();
    lyricsRevision.addListener(_onLyricsRevision);
    _bindTrack();
    _posSub = _safeAudio()?.player.positionStream.listen(_onPosition);
  }

  @override
  void didUpdateWidget(covariant DesktopLyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (lyricsTrackKey(oldWidget.track) != lyricsTrackKey(widget.track)) {
      _lineKeys.clear();
      _curIdx = -1;
      _hoveredLine = null;
      _userScrolledAt = DateTime.fromMillisecondsSinceEpoch(0);
      if (_scrollCtrl.hasClients) {
        _scrollCtrl.jumpTo(0);
      }
      _bindTrack();
    }
  }

  @override
  void dispose() {
    _posSub?.cancel();
    lyricsRevision.removeListener(_onLyricsRevision);
    _scrollCtrl.dispose();
    super.dispose();
  }

  LyricsData _normalizeLrcIfNeeded(LyricsData raw) {
    if (raw.synced.isNotEmpty) return raw;
    if (RegExp(r'\[\d{1,3}[:.]\d{2}').hasMatch(raw.plain)) {
      final parsed = parseLrcContent(
        raw.plain,
        trackDurationSec: widget.track.durationSec > 0
            ? widget.track.durationSec
            : null,
      );
      if (parsed != null && parsed.synced.isNotEmpty) {
        return raw.copyWith(synced: parsed.synced);
      }
    }
    return raw;
  }

  void _bindTrack() {
    final key = lyricsTrackKey(widget.track);
    _trackKey = key;
    _alt = peekLyricsAlt(widget.track);
    _offsetSec = peekLyricsOffset(key);
    final cached = peekCachedLyrics(widget.track);
    if (cached != null) {
      _data = _normalizeLrcIfNeeded(cached.$1);
      _sourceLabel = cached.$2;
      _loading = false;
      _hasError = false;
      _syncCurIdx();
    } else {
      _data = null;
      _sourceLabel = null;
      _loading = true;
      _hasError = false;
      _curIdx = -1;
      unawaited(_loadInitial(key));
    }
    unawaited(_hydrateOffset(key));
  }

  Future<void> _hydrateOffset(String key) async {
    final saved = await getLyricsOffset(key);
    if (!mounted || _trackKey != key) return;
    if ((saved - _offsetSec).abs() > 1e-6) {
      setState(() {
        _offsetSec = saved;
        _syncCurIdx(instantScrollIfInit: false);
      });
    }
  }

  Future<void> _loadInitial(String key) async {
    try {
      var res = await fetchLyricsWithFallback(widget.track);
      if (res == null) {
        final local = await lyrics(
          title: widget.track.title,
          artist: widget.track.artist,
          durationSec: widget.track.durationSec,
        ).catchError((_) => null);
        if (local != null) {
          final data = _normalizeLrcIfNeeded(
            LyricsData.fromSongLyrics(local, provider: 'lrclib', aligned: true),
          );
          if (data.isNotEmpty) {
            res = (data, 'LRCLIB');
          }
        }
      }
      if (!mounted || _trackKey != key) return;
      setState(() {
        _data = res == null ? null : _normalizeLrcIfNeeded(res.$1);
        _sourceLabel = res?.$2;
        _alt = peekLyricsAlt(widget.track);
        _loading = false;
        _hasError = false;
        _syncCurIdx();
      });
    } catch (_) {
      if (!mounted || _trackKey != key) return;
      setState(() {
        _loading = false;
        _hasError = true;
      });
    }
  }

  void _onLyricsRevision() {
    if (!mounted) return;
    final nextOff = peekLyricsOffset(_trackKey);
    final cached = peekCachedLyrics(widget.track);
    final nextAlt = peekLyricsAlt(widget.track);
    var changed = false;
    if ((nextOff - _offsetSec).abs() > 1e-6) {
      _offsetSec = nextOff;
      changed = true;
    }
    if (cached != null) {
      final norm = _normalizeLrcIfNeeded(cached.$1);
      if (norm != _data || cached.$2 != _sourceLabel) {
        _data = norm;
        _sourceLabel = cached.$2;
        _loading = false;
        _hasError = false;
        changed = true;
      }
    }
    if (nextAlt != _alt) {
      _alt = nextAlt;
      changed = true;
    }
    if (changed) {
      setState(() => _syncCurIdx(instantScrollIfInit: false));
    }
  }

  Future<void> _adjustOffset(double delta) async {
    tick();
    final next = (_offsetSec + delta).clamp(-10.0, 10.0);
    final snapped = (next * 2.0).round() / 2.0;
    if ((snapped - _offsetSec).abs() < 1e-6) return;
    setState(() {
      _offsetSec = snapped;
      _syncCurIdx(instantScrollIfInit: false);
    });
    await setLyricsOffset(_trackKey, snapped);
  }

  Future<void> _resetOffset() async {
    if (_offsetSec.abs() < 1e-6) return;
    tick();
    setState(() {
      _offsetSec = 0.0;
      _syncCurIdx(instantScrollIfInit: false);
    });
    await setLyricsOffset(_trackKey, 0.0);
  }

  Future<void> _cycleLyrics({bool retryCurrentSlot = false}) async {
    if (_refreshing) return;
    tick();
    final key = _trackKey;
    final nextAlt = (retryCurrentSlot || _data == null) ? 0 : (_alt + 1) % 3;
    setState(() {
      _refreshing = true;
      _hasError = false;
    });
    try {
      final res = await fetchLyricsWithFallback(
        widget.track,
        refresh: true,
        alt: nextAlt,
      );
      if (!mounted || _trackKey != key) return;
      if (res != null) {
        _lineKeys.clear();
        _curIdx = -1;
        setState(() {
          _data = _normalizeLrcIfNeeded(res.$1);
          _sourceLabel = res.$2;
          _alt = nextAlt;
          _loading = false;
          _refreshing = false;
          _syncCurIdx();
        });
      } else {
        setState(() {
          _alt = nextAlt;
          _loading = false;
          _refreshing = false;
        });
      }
    } catch (_) {
      if (!mounted || _trackKey != key) return;
      setState(() {
        _loading = false;
        _refreshing = false;
        if (_data == null) _hasError = true;
      });
    }
  }

  void _scrollToLine(int idx, {bool instant = false}) {
    if (!_scrollCtrl.hasClients) return;
    final lineCtx = _lineKeys[idx]?.currentContext;
    if (lineCtx == null) return;
    final ro = lineCtx.findRenderObject();
    if (ro == null || !ro.attached) return;
    final viewport = RenderAbstractViewport.maybeOf(ro);
    if (viewport == null) return;
    final revealed = viewport.getOffsetToReveal(
      ro,
      widget.stage ? 0.35 : (widget.immersive ? 0.38 : 0.34),
    );
    final pos = _scrollCtrl.position;
    final target = revealed.offset.clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if ((target - pos.pixels).abs() < 2.0) return;
    if (instant || isAnimationsOff || MediaQuery.disableAnimationsOf(context)) {
      _scrollCtrl.jumpTo(target);
    } else {
      _scrollCtrl.animateTo(
        target,
        duration: Duration(
          milliseconds: isReducedMotion ? 130 : (widget.stage ? 300 : 240),
        ),
        curve: Curves.easeOutCubic,
      );
    }
  }

  String _formatOffsetChip(double off) {
    final sign = off > 0 ? '+' : '−';
    return tr('{v} с').replaceAll('{v}', '$sign${decimal(off.abs(), 1)}');
  }

  Widget _toolbarPill({
    required ColorScheme cs,
    required String label,
    required String tooltip,
    required VoidCallback? onTap,
    bool active = false,
    IconData? icon,
    bool spinning = false,
  }) {
    final bg = active
        ? cs.primary.withValues(alpha: 0.24)
        : (widget.immersive
            ? Colors.white.withValues(alpha: 0.10)
            : cs.surfaceContainerHighest.withValues(alpha: 0.72));
    final fg = active
        ? (widget.immersive ? Colors.white : cs.primary)
        : (onTap == null
            ? cs.onSurfaceVariant.withValues(alpha: 0.35)
            : (widget.immersive
                ? Colors.white.withValues(alpha: 0.85)
                : cs.onSurfaceVariant));
    return Tooltip(
      message: tooltip,
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(999),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(999),
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: label.isEmpty ? 7 : 9,
              vertical: 5,
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (spinning)
                  SizedBox.square(
                    dimension: 13,
                    child: CircularProgressIndicator(
                      strokeWidth: 1.8,
                      color: fg,
                    ),
                  )
                else if (icon != null)
                  Icon(icon, size: 14, color: fg),
                if ((spinning || icon != null) && label.isNotEmpty)
                  const SizedBox(width: 4),
                if (label.isNotEmpty)
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      color: fg,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _openLyricsMenu(
    BuildContext btnCtx,
    LyricsData? l,
    String badge,
  ) async {
    final box = btnCtx.findRenderObject() as RenderBox?;
    final overlayBox =
        Overlay.of(btnCtx).context.findRenderObject() as RenderBox?;
    if (box == null || overlayBox == null) return;
    tick();

    final cs = Theme.of(btnCtx).colorScheme;
    final hasSynced = l != null && l.synced.isNotEmpty;
    final hasOffset = _offsetSec.abs() >= 0.05;

    final topLeft = box.localToGlobal(Offset.zero, ancestor: overlayBox);
    final bottomRight = box.localToGlobal(
      box.size.bottomRight(Offset.zero),
      ancestor: overlayBox,
    );
    final position = RelativeRect.fromRect(
      Rect.fromPoints(topLeft, bottomRight),
      Offset.zero & overlayBox.size,
    );

    final items = <PopupMenuEntry<_LyricsMenuAction>>[
      PopupMenuItem<_LyricsMenuAction>(
        enabled: false,
        height: 34,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (hasSynced) ...[
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  color: cs.primary,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 8),
            ],
            Flexible(
              child: Text(
                badge,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
      const PopupMenuDivider(height: 8),
      if (hasSynced) ...[
        PopupMenuItem<_LyricsMenuAction>(
          value: _LyricsMenuAction.earlier,
          enabled: _offsetSec > -10.0,
          height: 40,
          child: Row(
            children: [
              Icon(
                Icons.fast_rewind_rounded,
                size: 17,
                color: _offsetSec > -10.0
                    ? cs.onSurface
                    : cs.onSurfaceVariant.withValues(alpha: 0.35),
              ),
              const SizedBox(width: 10),
              Expanded(child: Text(tr('Раньше на 0,5 с'))),
              const SizedBox(width: 10),
              Text(
                tr('−0,5 с'),
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: cs.onSurfaceVariant,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
        PopupMenuItem<_LyricsMenuAction>(
          value: _LyricsMenuAction.later,
          enabled: _offsetSec < 10.0,
          height: 40,
          child: Row(
            children: [
              Icon(
                Icons.fast_forward_rounded,
                size: 17,
                color: _offsetSec < 10.0
                    ? cs.onSurface
                    : cs.onSurfaceVariant.withValues(alpha: 0.35),
              ),
              const SizedBox(width: 10),
              Expanded(child: Text(tr('Позже на 0,5 с'))),
              const SizedBox(width: 10),
              Text(
                tr('+0,5 с'),
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w700,
                  color: cs.onSurfaceVariant,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
        if (hasOffset)
          PopupMenuItem<_LyricsMenuAction>(
            value: _LyricsMenuAction.reset,
            height: 40,
            child: Row(
              children: [
                Icon(Icons.restart_alt_rounded, size: 17, color: cs.primary),
                const SizedBox(width: 10),
                Expanded(child: Text(tr('Сбросить сдвиг'))),
                const SizedBox(width: 10),
                Text(
                  tr('{v} с').replaceAll('{v}', decimal(0.0, 1)),
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: cs.primary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
        const PopupMenuDivider(height: 8),
      ],
      PopupMenuItem<_LyricsMenuAction>(
        value: _LyricsMenuAction.cycle,
        enabled: !_refreshing,
        height: 40,
        child: Row(
          children: [
            Icon(
              Icons.refresh_rounded,
              size: 17,
              color: _refreshing
                  ? cs.onSurfaceVariant.withValues(alpha: 0.35)
                  : cs.onSurface,
            ),
            const SizedBox(width: 10),
            Expanded(child: Text(tr('Другой текст'))),
          ],
        ),
      ),
    ];

    final selected = await showMenu<_LyricsMenuAction>(
      context: btnCtx,
      position: position,
      color: DesktopTokens.menuSurface(btnCtx),
      surfaceTintColor: Colors.transparent,
      elevation: 8,
      shape: DesktopTokens.menuShape(btnCtx),
      items: items,
    );
    if (!mounted || selected == null) return;
    switch (selected) {
      case _LyricsMenuAction.earlier:
        unawaited(_adjustOffset(-0.5));
      case _LyricsMenuAction.later:
        unawaited(_adjustOffset(0.5));
      case _LyricsMenuAction.reset:
        unawaited(_resetOffset());
      case _LyricsMenuAction.cycle:
        unawaited(_cycleLyrics());
    }
  }

  Widget _wrapWithDiscreetMenu(
    BuildContext context, {
    required Widget child,
    required LyricsData? l,
    required String badge,
  }) {
    final hasSynced = l != null && l.synced.isNotEmpty;
    final hasOffset = hasSynced && _offsetSec.abs() >= 0.05;
    return Stack(
      fit: StackFit.expand,
      children: [
        child,
        Positioned(
          right: 10,
          bottom: 10,
          child: _DiscreetLyricsCornerControl(
            immersive: widget.immersive,
            refreshing: _refreshing,
            offsetLabel: hasOffset ? _formatOffsetChip(_offsetSec) : null,
            onResetOffset: hasOffset ? () => unawaited(_resetOffset()) : null,
            onOpenMenu: (btnCtx) => _openLyricsMenu(btnCtx, l, badge),
          ),
        ),
      ],
    );
  }

  Widget _wrapStageEdgeFade(BuildContext context, Widget child) {
    if (!widget.stage || isAnimationsOff) return child;
    final glass = DesktopTokens.isGlass();
    if (!glass) {
      final bg = DesktopTokens.mainSurface(context, glass: false);
      final bgClear = bg.withValues(alpha: 0.0);
      return Stack(
        fit: StackFit.expand,
        children: [
          child,
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            height: 38,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [bg, bgClear],
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            height: 48,
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [bgClear, bg],
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    }
    if (isReducedMotion) return child;
    return ShaderMask(
      blendMode: BlendMode.dstIn,
      shaderCallback: (rect) => const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          Colors.transparent,
          Colors.black,
          Colors.black,
          Colors.transparent,
        ],
        stops: [0.0, 0.08, 0.88, 1.0],
      ).createShader(rect),
      child: child,
    );
  }

  Widget _buildLineContent(
    BuildContext context,
    ThemeData theme,
    String rawText, {
    required bool active,
    required bool passed,
    required bool hovered,
  }) {
    final cs = theme.colorScheme;
    final baseColor = widget.immersive ? Colors.white : cs.onSurface;
    final double inactiveAlpha;
    if (widget.stage) {
      inactiveAlpha = hovered ? 0.84 : (passed ? 0.18 : 0.34);
    } else {
      inactiveAlpha = hovered
          ? 0.90
          : (passed
              ? (widget.immersive ? 0.34 : 0.32)
              : (widget.immersive ? 0.50 : 0.52));
    }
    final color = active ? baseColor : baseColor.withValues(alpha: inactiveAlpha);
    final fontSize = widget.stage
        ? 22.0
        : (widget.immersive ? 24.0 : 18.0);
    final trimmed = rawText.trim();
    return trimmed.isEmpty
        ? Text(
            '♪',
            style: TextStyle(
              fontSize: fontSize,
              fontWeight: FontWeight.w800,
              color: color,
            ),
          )
        : _buildMultiSubLines(
            context,
            trimmed,
            fontSize: fontSize,
            color: color,
            active: active,
            inactiveAlpha: inactiveAlpha,
            baseColor: baseColor,
          );
  }

  Widget _buildMultiSubLines(
    BuildContext context,
    String trimmed, {
    required double fontSize,
    required Color color,
    required bool active,
    required double inactiveAlpha,
    required Color baseColor,
  }) {
    final subLines = trimmed
        .split('\n')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (subLines.length <= 1) {
      final style = TextStyle(
        fontSize: fontSize,
        fontWeight: widget.stage
            ? FontWeight.w800
            : (active ? FontWeight.w800 : FontWeight.w700),
        height: widget.stage ? 1.30 : 1.26,
        letterSpacing: widget.stage ? -0.25 : -0.2,
        color: color,
        shadows: active && widget.immersive
            ? [
                Shadow(
                  color: Colors.black.withValues(alpha: 0.36),
                  blurRadius: 16,
                  offset: const Offset(0, 2),
                ),
              ]
            : null,
      );
      if (widget.stage &&
          isSmoothMotion &&
          !MediaQuery.disableAnimationsOf(context)) {
        return AnimatedScale(
          scale: active ? 1.05 : 1.0,
          alignment: Alignment.centerLeft,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
          child: Text(subLines.first, style: style),
        );
      }
      return Text(subLines.first, style: style);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          subLines.first,
          style: TextStyle(
            fontSize: fontSize,
            fontWeight: active ? FontWeight.w800 : FontWeight.w700,
            height: widget.stage ? 1.26 : 1.24,
            letterSpacing: widget.stage ? -0.25 : null,
            color: color,
          ),
        ),
        for (final sub in subLines.skip(1))
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Text(
              sub,
              style: TextStyle(
                fontSize: fontSize * 0.78,
                fontWeight: FontWeight.w600,
                height: 1.26,
                color: baseColor.withValues(
                  alpha: active ? 0.78 : inactiveAlpha * 0.88,
                ),
              ),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<AnimationQuality>(
      valueListenable: animQuality,
      builder: (context, _, _) => _buildBody(context),
    );
  }

  Widget _buildBody(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    if (_loading) {
      return Center(
        child: SizedBox.square(
          dimension: widget.stage ? 24 : 32,
          child: CircularProgressIndicator(
            strokeWidth: widget.stage ? 2.2 : 3.0,
          ),
        ),
      );
    }

    if (_hasError && _data == null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.stage) ...[
                Icon(
                  Icons.music_note_rounded,
                  size: 28,
                  color: cs.onSurfaceVariant.withValues(alpha: 0.35),
                ),
                const SizedBox(height: 10),
              ],
              Text(
                tr('Сервис текстов сейчас недоступен — попробуй позже'),
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: widget.stage ? 14.5 : null,
                  color: widget.immersive
                      ? Colors.white.withValues(alpha: 0.72)
                      : cs.onSurfaceVariant.withValues(
                          alpha: widget.stage ? 0.65 : 1.0,
                        ),
                ),
              ),
              const SizedBox(height: 12),
              _toolbarPill(
                cs: cs,
                label: tr('Обновить текст'),
                tooltip: tr('Обновить текст'),
                icon: Icons.refresh_rounded,
                spinning: _refreshing,
                onTap: _refreshing
                    ? null
                    : () => _cycleLyrics(retryCurrentSlot: true),
              ),
            ],
          ),
        ),
      );
    }

    final l = _data;
    if (l == null || l.isEmpty) {
      final body = Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.stage) ...[
                Icon(
                  Icons.lyrics_outlined,
                  size: 28,
                  color: cs.onSurfaceVariant.withValues(alpha: 0.35),
                ),
                const SizedBox(height: 10),
              ],
              Text(
                tr('Текст для этой песни не нашёлся'),
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: widget.stage ? 14.5 : null,
                  color: widget.immersive
                      ? Colors.white.withValues(alpha: 0.72)
                      : cs.onSurfaceVariant.withValues(
                          alpha: widget.stage ? 0.65 : 1.0,
                        ),
                ),
              ),
              const SizedBox(height: 12),
              _toolbarPill(
                cs: cs,
                label: tr('Обновить текст'),
                tooltip: tr('Обновить текст'),
                icon: Icons.refresh_rounded,
                spinning: _refreshing,
                onTap: _refreshing
                    ? null
                    : () => _cycleLyrics(retryCurrentSlot: true),
              ),
            ],
          ),
        ),
      );
      if (widget.stage) return body;
      return _wrapWithDiscreetMenu(
        context,
        child: body,
        l: l,
        badge: tr('Текст песни'),
      );
    }

    if (l.instrumental) {
      final body = Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.stage) ...[
              Icon(
                Icons.music_note_rounded,
                size: 28,
                color: cs.onSurfaceVariant.withValues(alpha: 0.38),
              ),
              const SizedBox(height: 10),
            ],
            Text(
              tr('Инструментал — без слов'),
              style: TextStyle(
                fontSize: widget.stage ? 15.5 : (widget.immersive ? 18 : 14),
                fontWeight: widget.stage ? FontWeight.w600 : FontWeight.w500,
                color: widget.immersive
                    ? Colors.white.withValues(alpha: 0.75)
                    : cs.onSurfaceVariant.withValues(
                        alpha: widget.stage ? 0.65 : 1.0,
                      ),
              ),
            ),
          ],
        ),
      );
      if (widget.stage) return body;
      return _wrapWithDiscreetMenu(
        context,
        child: body,
        l: l,
        badge: tr('Инструментал — без слов'),
      );
    }

    final src = formatLyricsProvider(l.provider) ?? _sourceLabel ?? 'LRCLIB';

    if (l.synced.isEmpty) {
      final scroll = SingleChildScrollView(
        controller: _scrollCtrl,
        padding: EdgeInsets.fromLTRB(
          widget.stage ? 10 : (widget.immersive ? 6 : 14),
          widget.stage ? 36 : 10,
          widget.stage ? 14 : (widget.immersive ? 6 : 14),
          widget.stage ? 72 : 48,
        ),
        child: SelectableText(
          l.plain,
          style: TextStyle(
            fontSize: widget.stage ? 18.5 : (widget.immersive ? 19 : 15.5),
            height: widget.stage ? 1.72 : 1.62,
            fontWeight: FontWeight.w500,
            color: widget.immersive
                ? Colors.white.withValues(alpha: 0.88)
                : cs.onSurface.withValues(alpha: widget.stage ? 0.86 : 0.90),
          ),
        ),
      );
      if (widget.stage) {
        return _wrapStageEdgeFade(context, scroll);
      }
      final badge = '${tr('Текст')} · $src';
      return _wrapWithDiscreetMenu(
        context,
        child: scroll,
        l: l,
        badge: badge,
      );
    }

    final badge = '${tr('Синхронизировано')} · $src';
    final cur = _curIdx;
    final curTime = cur >= 0 && cur < l.synced.length
        ? l.synced[cur].timeSec
        : double.negativeInfinity;
    final vPad = widget.stage ? 110.0 : (widget.immersive ? 120.0 : 52.0);

    final syncedScroll = RepaintBoundary(
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerSignal: (event) {
          if (event is PointerScrollEvent) {
            _userScrolledAt = DateTime.now();
          }
        },
        child: NotificationListener<UserScrollNotification>(
          onNotification: (n) {
            _userScrolledAt = DateTime.now();
            return false;
          },
          child: SingleChildScrollView(
            controller: _scrollCtrl,
            padding: EdgeInsets.fromLTRB(
              widget.stage ? 8 : (widget.immersive ? 6 : 12),
              widget.stage ? 40 : (widget.immersive ? 48 : 12),
              widget.stage ? 12 : (widget.immersive ? 6 : 12),
              vPad,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var i = 0; i < l.synced.length; i++)
                  _SyncedLineRow(
                    key: _keyFor(i),
                    active: cur >= 0 &&
                        (i == cur ||
                            (l.synced[i].timeSec - curTime).abs() <= 0.04),
                    immersive: widget.immersive,
                    stage: widget.stage,
                    onHover: (h) {
                      if (_hoveredLine != (h ? i : null)) {
                        setState(() => _hoveredLine = h ? i : null);
                      }
                    },
                    onTap: () {
                      tick();
                      final durMs = audio.player.duration?.inMilliseconds ??
                          (widget.track.durationSec * 1000).round();
                      final durSec = durMs / 1000.0;
                      var seekSec = math.max(
                        0.0,
                        l.synced[i].timeSec + _offsetSec,
                      );
                      if (durSec > 4.0) {
                        seekSec = math.min(
                          seekSec,
                          math.max(0.0, durSec - 1.8),
                        );
                      }
                      audio.seek(
                        Duration(milliseconds: (seekSec * 1000).round()),
                      );
                    },
                    child: _buildLineContent(
                      context,
                      theme,
                      l.synced[i].text,
                      active: cur >= 0 &&
                          (i == cur ||
                              (l.synced[i].timeSec - curTime).abs() <= 0.04),
                      passed: cur >= 0 && i < cur,
                      hovered: _hoveredLine == i,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );

    if (widget.stage) {
      return _wrapStageEdgeFade(context, syncedScroll);
    }

    return _wrapWithDiscreetMenu(
      context,
      child: syncedScroll,
      l: l,
      badge: badge,
    );
  }
}

enum _LyricsMenuAction { earlier, later, reset, cycle }

class _DiscreetLyricsCornerControl extends StatefulWidget {
  const _DiscreetLyricsCornerControl({
    required this.immersive,
    required this.refreshing,
    required this.offsetLabel,
    required this.onResetOffset,
    required this.onOpenMenu,
  });

  final bool immersive;
  final bool refreshing;
  final String? offsetLabel;
  final VoidCallback? onResetOffset;
  final Future<void> Function(BuildContext btnCtx) onOpenMenu;

  @override
  State<_DiscreetLyricsCornerControl> createState() =>
      _DiscreetLyricsCornerControlState();
}

class _DiscreetLyricsCornerControlState
    extends State<_DiscreetLyricsCornerControl> {
  bool _hovered = false;
  bool _menuOpen = false;

  Future<void> _handleOpen(BuildContext btnCtx) async {
    if (_menuOpen) return;
    setState(() => _menuOpen = true);
    try {
      await widget.onOpenMenu(btnCtx);
    } finally {
      if (mounted) {
        setState(() => _menuOpen = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final active = _hovered || _menuOpen || widget.refreshing;
    final fg = widget.immersive
        ? Colors.white.withValues(alpha: active ? 0.96 : 0.82)
        : (active ? cs.onSurface : cs.onSurfaceVariant);

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (widget.offsetLabel != null) ...[
            Tooltip(
              message: tr('Сбросить сдвиг'),
              child: Material(
                color: cs.primary.withValues(alpha: active ? 0.24 : 0.16),
                borderRadius: BorderRadius.circular(999),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: widget.onResetOffset,
                  borderRadius: BorderRadius.circular(999),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 5,
                    ),
                    child: Text(
                      widget.offsetLabel!,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: widget.immersive ? Colors.white : cs.primary,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
          ],
          Builder(
            builder: (btnCtx) => Tooltip(
              message: tr('Параметры текста'),
              child: AnimatedOpacity(
                duration: const Duration(milliseconds: 160),
                curve: Curves.easeOutCubic,
                opacity: active ? 0.95 : 0.38,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  curve: Curves.easeOutCubic,
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    color: active
                        ? (widget.immersive
                            ? Colors.white.withValues(alpha: 0.14)
                            : cs.surfaceContainerHighest.withValues(alpha: 0.88))
                        : (widget.immersive
                            ? Colors.white.withValues(alpha: 0.04)
                            : cs.surfaceContainerHighest.withValues(alpha: 0.22)),
                    shape: BoxShape.circle,
                  ),
                  child: Material(
                    color: Colors.transparent,
                    shape: const CircleBorder(),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      key: const ValueKey('desktop_lyrics_options_btn'),
                      customBorder: const CircleBorder(),
                      onTap: () => unawaited(_handleOpen(btnCtx)),
                      child: Center(
                        child: widget.refreshing
                            ? SizedBox.square(
                                dimension: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.8,
                                  color: fg,
                                ),
                              )
                            : Icon(
                                Icons.more_horiz_rounded,
                                size: 17,
                                color: fg,
                              ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _SyncedLineRow extends StatelessWidget {
  const _SyncedLineRow({
    super.key,
    required this.active,
    required this.immersive,
    this.stage = false,
    required this.onHover,
    required this.onTap,
    required this.child,
  });

  final bool active;
  final bool immersive;
  final bool stage;
  final ValueChanged<bool> onHover;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => onHover(true),
      onExit: (_) => onHover(false),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(14),
        hoverColor: immersive
            ? Colors.white.withValues(alpha: 0.08)
            : (stage ? cs.onSurface.withValues(alpha: 0.04) : null),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            stage ? 10 : 6,
            stage ? 10 : (immersive ? 10 : 6),
            stage ? 22 : 8,
            stage ? 10 : (immersive ? 10 : 6),
          ),
          child: child,
        ),
      ),
    );
  }
}
