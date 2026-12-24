import 'dart:async';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import '../poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:flutter/rendering.dart';

import '../album_page.dart' show openAlbum;
import '../ambient_pulse.dart' show AmbientPulse;
import '../anim_settings.dart'
    show AnimationQuality, animQuality, isAnimationsOff, isReducedMotion, isSmoothMotion;
import '../api.dart' show Api;
import '../art.dart' show artImage;
import '../flow_surface.dart' show FlowTrackRowHighlight;
import '../artist_page.dart' show openArtist, showTrackMenu;
import '../audio.dart' show PolyAudioHandler;
import '../i18n.dart' show decimal, tr;
import '../lava_glass.dart';
import '../theme.dart' show isDualAccentPreset, isLavaGlassPreset, themePreset;
import '../karaoke_text.dart';
import '../lyric_hit.dart'
    show
        LyricsData,
        LyricTimingStatus,
        timingStatusFor,
        ensureLyricTiming,
        cycleTrackLyricsProvider,
        fetchLyricsWithFallback,
        findActiveLyricIndex,
        formatLyricsProvider,
        formatLyricsTempo,
        getLyricsOffset,
        getLyricsTempo,
        kLyricsTempoStep,
        kMaxLyricsTempo,
        kMinLyricsTempo,
        lyricSeekTargetSec,
        lyricsRevision,
        lyricsTrackKey,
        parseLrcContent,
        peekCachedLyrics,
        peekLyricsAlt,
        peekLyricsOffset,
        peekLyricsTempo,
        realignCachedLyricsWithDuration,
        setLyricsOffset,
        setLyricsTempo,
        snapLyricsTempo;
import '../main.dart' show audio;
import '../poly_minimal_icons.dart' show PolyIconKind, PolyMinimalIcon;
import '../settings_page.dart' show tick;
import '../smart_wave.dart' show smartWave;
import '../src/rust/api/core.dart' show Track, related;
import '../src/rust/api/library.dart' show lyrics;
import 'desktop_motion.dart'
    show
        DesktopHorizontalTabTransition,
        DesktopSmoothScrollWrapper;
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

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ValueListenableBuilder<String>(
      valueListenable: themePreset,
      builder: (context, _, _) {
        final lava = isLavaGlassPreset();
        return Container(
          decoration: BoxDecoration(
            border: Border(
              bottom: BorderSide(
                color: cs.onSurface.withValues(alpha: 0.09),
                width: 1.0,
              ),
            ),
          ),
          child: Row(
            children: [
              Flexible(
                child: _TabPill(
                  label: tr('Далее'),
                  selected: mode == DesktopSideMode.queue ||
                      mode == DesktopSideMode.none,
                  lava: lava,
                  onTap: () => onSelect(DesktopSideMode.queue),
                ),
              ),
              const SizedBox(width: 14),
              Flexible(
                child: _TabPill(
                  label: tr('Текст'),
                  selected: mode == DesktopSideMode.lyrics,
                  lava: lava,
                  onTap: () => onSelect(DesktopSideMode.lyrics),
                ),
              ),
              const SizedBox(width: 14),
              Flexible(
                child: _TabPill(
                  label: tr('Похожие'),
                  selected: mode == DesktopSideMode.related,
                  lava: lava,
                  onTap: () => onSelect(DesktopSideMode.related),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _TabPill extends StatelessWidget {
  const _TabPill({
    required this.label,
    required this.selected,
    required this.onTap,
    this.lava = false,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final bool lava;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final activeColor = lava ? LavaGlassPalette.satinWhite : cs.onSurface;
    return InkWell(
      onTap: onTap,
      splashFactory: NoSplash.splashFactory,
      highlightColor: Colors.transparent,
      hoverColor: Colors.transparent,
      child: Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AnimatedDefaultTextStyle(
              duration: const Duration(milliseconds: 160),
              curve: Curves.easeOutCubic,
              style: DefaultTextStyle.of(context).style.copyWith(
                fontSize: 13.5,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                letterSpacing: -0.15,
                color: selected
                    ? activeColor
                    : cs.onSurfaceVariant.withValues(alpha: 0.64),
              ),
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(height: 9),
            AnimatedContainer(
              duration: const Duration(milliseconds: 180),
              curve: Curves.easeOutCubic,
              height: 2.0,
              width: selected ? 28.0 : 0.0,
              decoration: BoxDecoration(
                color: activeColor,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
          ],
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
  bool _startingWave = false;
  PolyAudioHandler? _boundHandler;
  Stream<PlaybackState>? _playbackStateStream;

  void _ensurePlaybackStream(PolyAudioHandler? handler) {
    if (identical(handler, _boundHandler) &&
        (handler == null || _playbackStateStream != null)) {
      return;
    }
    _boundHandler = handler;
    _playbackStateStream = handler?.playbackState.distinct(
      (a, b) => a.playing == b.playing && a.queueIndex == b.queueIndex,
    );
  }

  @override
  void initState() {
    super.initState();
    _ensurePlaybackStream(_safeAudio());
  }

  @override
  void didUpdateWidget(covariant _SideQueuePane oldWidget) {
    super.didUpdateWidget(oldWidget);
    _ensurePlaybackStream(_safeAudio());
  }

  @override
  void dispose() {
    super.dispose();
  }

  Future<void> _startWave() async {
    if (_startingWave) return;
    final gen = Api.instance.sessionGeneration;
    setState(() => _startingWave = true);
    try {
      final list = await smartWave();
      if (!mounted || gen != Api.instance.sessionGeneration) return;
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
    if (index < 0 || index >= audio.tracks.length) return;
    await audio.skipToQueueItem(index);
    if (!mounted) return;
    if (!audio.player.playing) {
      if (audio.room != null) {
        // `jump` already sets `playing: true` on the room server; start local
        // playback directly without sending a redundant `play` action.
        unawaited(audio.player.play());
      } else {
        unawaited(audio.play());
      }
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
    _ensurePlaybackStream(handler);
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
          stream: _playbackStateStream,
          initialData: handler.playbackState.valueOrNull,
          builder: (context, pbSnap) {
            final playing = pbSnap.data?.playing ?? handler.player.playing;
            final tracks = List<Track>.of(handler.tracks);
            final curIdx = (handler.player.currentIndex ?? 0)
                .clamp(0, math.max(0, tracks.length - 1))
                .toInt();
            final currentTrack = tracks.isNotEmpty ? tracks[curIdx] : null;

            if (currentTrack == null || tracks.isEmpty) {
              final isDark = Theme.of(context).brightness == Brightness.dark;
              final ink = isDark ? Colors.white : const Color(0xFF101012);
              return SizedBox.expand(
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        PolyMinimalIcon(
                          PolyIconKind.queue,
                          size: 28,
                          color: ink.withValues(alpha: 0.32),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          tr('Очередь пуста'),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: ink.withValues(alpha: 0.54),
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 14),
                        Material(
                          color: isDark ? Colors.white : const Color(0xFF101012),
                          shape: const StadiumBorder(),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            onTap: _startingWave ? null : _startWave,
                            child: SizedBox(
                              height: 36,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 17,
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (_startingWave)
                                      SizedBox.square(
                                        dimension: 15,
                                        child: PolyLiquidLoader(
                                          strokeWidth: 2,
                                          color: isDark
                                              ? Colors.black
                                              : Colors.white,
                                        ),
                                      )
                                    else
                                      Icon(
                                        Icons.play_arrow_rounded,
                                        size: 17.5,
                                        color: isDark
                                            ? Colors.black
                                            : Colors.white,
                                      ),
                                    const SizedBox(width: 6),
                                    Text(
                                      tr('Моя волна'),
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w600,
                                        color: isDark
                                            ? Colors.black
                                            : Colors.white,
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
                ),
              );
            }

            final upcomingCount = math.max(0, tracks.length - (curIdx + 1));

            return ListView.builder(
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 16),
              itemCount: 3 + (upcomingCount == 0 ? 1 : upcomingCount),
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
                                                  ? cs.onSurface.withValues(alpha: 0.12)
                                                  : Colors.transparent,
                                              borderRadius:
                                                  BorderRadius.circular(8),
                                            ),
                                            child: PolyMinimalIcon(
                                              PolyIconKind.shuffle,
                                              size: 15.5,
                                              active: shuf,
                                              color: shuf
                                                  ? cs.onSurface
                                                  : cs.onSurfaceVariant,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    if (upcomingCount > 0) ...[
                                      const SizedBox(width: 2),
                                      InkWell(
                                        borderRadius:
                                            BorderRadius.circular(8),
                                        onTap: _clearUpcoming,
                                        child: Padding(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 4,
                                          ),
                                          child: Text(
                                            tr('Очистить'),
                                            style: TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.w500,
                                              color: cs.onSurfaceVariant,
                                            ),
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
                            if (realIdx < 0 || realIdx >= tracks.length) {
                              return const SizedBox.shrink();
                            }
                            return _QueueTrackTile(
                              track: tracks[realIdx],
                              active: false,
                              playing: playing,
                              onTap: () => _jumpTo(realIdx),
                            );
                          },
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
    final lava = isLavaGlassPreset();
    final t = widget.track;
    final durStr = _fmtSec(t.durationSec);
    final titleColor = lava
        ? (widget.active ? LavaGlassPalette.satinWhite : cs.onSurface)
        : cs.onSurface;
    final subColor = lava
        ? (widget.active
            ? const Color(0xFFA2A8B4)
            : cs.onSurfaceVariant)
        : cs.onSurfaceVariant;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onSecondaryTapDown: (d) => showTrackMenu(context, t),
        child: FlowTrackRowHighlight(
          active: widget.active,
          hovered: _hovered,
          radius: 8,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: widget.onTap,
              borderRadius: BorderRadius.circular(8),
              hoverColor: Colors.transparent,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                child: Row(
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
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
                      color: isDualAccentPreset()
                          ? cs.tertiary
                          : cs.onPrimaryContainer,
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
          child: PolyLiquidLoader(strokeWidth: 2.2),
        ),
      );
    }
    if (_error) {
      final isDark = Theme.of(context).brightness == Brightness.dark;
      final ink = isDark ? Colors.white : const Color(0xFF101012);
      return SizedBox.expand(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Text(
                  tr('Не удалось подобрать похожие треки'),
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: ink.withValues(alpha: 0.56),
                    fontSize: 13.2,
                  ),
                ),
                const SizedBox(height: 12),
                Material(
                  color: ink.withValues(alpha: isDark ? 0.055 : 0.045),
                  shape: StadiumBorder(
                    side: BorderSide(
                      color: ink.withValues(alpha: 0.12),
                      width: 1,
                    ),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () {
                      final k = _activeKey;
                      if (k != null) unawaited(_fetch(k, seed, force: true));
                    },
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 8,
                      ),
                      child: Text(
                        tr('Повторить'),
                        style: TextStyle(
                          fontSize: 12.8,
                          fontWeight: FontWeight.w500,
                          color: ink.withValues(alpha: 0.88),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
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
  int _renderEpoch = 0;
  double _offsetSec = 0.0;
  double _tempo = 1.0;

  void _applyNewLyricsData(
    LyricsData? nextData,
    String? nextLabel,
    int nextAlt,
  ) {
    _lineKeys.clear();
    _curIdx = -1;
    _userScrolledAt = DateTime.fromMillisecondsSinceEpoch(0);
    _renderEpoch++;
    _data = nextData;
    _sourceLabel = nextLabel;
    _alt = nextAlt;
    _loading = false;
    _hasError = false;
    if (nextData != null && nextData.synced.isNotEmpty) {
      _syncCurIdx(instantScrollIfInit: true);
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scrollCtrl.hasClients) return;
        _scrollCtrl.jumpTo(_scrollCtrl.position.minScrollExtent);
      });
    }
  }

  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration?>? _durSub;
  int _curIdx = -1;
  DateTime _userScrolledAt = DateTime.fromMillisecondsSinceEpoch(0);
  final ValueNotifier<bool> _stageScrolling = ValueNotifier<bool>(false);
  bool _localScrolling = false;
  late final Listenable _windowVisibilityListenable = Listenable.merge([
    WinPlatformService.instance.hiddenToTray,
    WinPlatformService.instance.windowMinimized,
  ]);

  void _onWindowVisibilityChanged() {
    if (!mounted || !WinPlatformService.instance.isWindowVisible) return;
    final pos = _safeAudio()?.player.position;
    if (pos != null) {
      _onPosition(pos);
    }
  }

  void _syncStageScrolling() {
    final next =
        _localScrolling || DesktopSmoothScrollWrapper.scrollingListenable.value;
    if (_stageScrolling.value != next) {
      _stageScrolling.value = next;
    }
  }

  GlobalKey _keyFor(int i) => _lineKeys.putIfAbsent(i, () => GlobalKey());

  int _computeSyncedIndex(Duration pos) {
    final l = _data;
    if (l == null || l.synced.isEmpty) return -1;
    return findActiveLyricIndex(
      l.synced,
      pos.inMilliseconds / 1000.0,
      offsetSec: _offsetSec,
      tempo: _tempo,
      leadSec: 0.22,
    );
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
    DesktopSmoothScrollWrapper.scrollingListenable
        .addListener(_syncStageScrolling);
    _windowVisibilityListenable.addListener(_onWindowVisibilityChanged);
    _bindTrack();
    _posSub = _safeAudio()?.player.positionStream.listen(_onPosition);
    _durSub = _safeAudio()?.player.durationStream.listen((dur) {
      if (!mounted || dur == null) return;
      final sec = dur.inMilliseconds / 1000.0;
      final cur = _safeAudio()?.current;
      if (sec > 10.0 && cur != null && lyricsTrackKey(cur) == _trackKey) {
        realignCachedLyricsWithDuration(widget.track, sec);
      }
    });
  }

  @override
  void didUpdateWidget(covariant DesktopLyricsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (lyricsTrackKey(oldWidget.track) != lyricsTrackKey(widget.track)) {
      _lineKeys.clear();
      _curIdx = -1;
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
    _durSub?.cancel();
    lyricsRevision.removeListener(_onLyricsRevision);
    DesktopSmoothScrollWrapper.scrollingListenable
        .removeListener(_syncStageScrolling);
    _windowVisibilityListenable.removeListener(_onWindowVisibilityChanged);
    _stageScrolling.dispose();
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
    _tempo = peekLyricsTempo(key);
    final cached = peekCachedLyrics(widget.track);
    if (cached != null) {
      ensureLyricTiming(widget.track);
      final liveDur = _safeAudio()?.player.duration;
      final cur = _safeAudio()?.current;
      if (liveDur != null && liveDur.inSeconds > 10 && cur != null && lyricsTrackKey(cur) == key) {
        realignCachedLyricsWithDuration(widget.track, liveDur.inMilliseconds / 1000.0);
      }
      final latest = peekCachedLyrics(widget.track) ?? cached;
      _data = _normalizeLrcIfNeeded(latest.$1);
      _sourceLabel = latest.$2;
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
    unawaited(_hydrateSyncPrefs(key));
  }

  Future<void> _hydrateSyncPrefs(String key) async {
    final savedOff = await getLyricsOffset(key);
    final savedTempo = await getLyricsTempo(key);
    if (!mounted || _trackKey != key) return;
    if ((savedOff - _offsetSec).abs() > 1e-6 || (savedTempo - _tempo).abs() > 1e-6) {
      setState(() {
        _offsetSec = savedOff;
        _tempo = savedTempo;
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
            if (!mounted || _trackKey != key) return;
            ensureLyricTiming(widget.track, fallback: data);
            res = peekCachedLyrics(widget.track);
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
    final nextTempo = peekLyricsTempo(_trackKey);
    final cached = peekCachedLyrics(widget.track);
    final nextAlt = peekLyricsAlt(widget.track);
    var changed = false;
    if ((nextOff - _offsetSec).abs() > 1e-6) {
      _offsetSec = nextOff;
      changed = true;
    }
    if ((nextTempo - _tempo).abs() > 1e-6) {
      _tempo = nextTempo;
      changed = true;
    }
    if (cached != null) {
      final norm = _normalizeLrcIfNeeded(cached.$1);
      if (norm != _data || cached.$2 != _sourceLabel) {
        setState(() => _applyNewLyricsData(norm, cached.$2, nextAlt));
        return;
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

  Future<void> _adjustTempo(double delta) async {
    tick();
    final snapped = snapLyricsTempo(_tempo + delta);
    if ((snapped - _tempo).abs() < 1e-6) return;
    setState(() {
      _tempo = snapped;
      _syncCurIdx(instantScrollIfInit: false);
    });
    await setLyricsTempo(_trackKey, snapped);
  }

  Future<void> _resetTempo() async {
    if ((_tempo - 1.0).abs() < 1e-6) return;
    tick();
    setState(() {
      _tempo = 1.0;
      _syncCurIdx(instantScrollIfInit: false);
    });
    await setLyricsTempo(_trackKey, 1.0);
  }

  Future<void> _cycleLyrics({bool retryCurrentSlot = false}) async {
    if (_refreshing) return;
    tick();
    final key = _trackKey;
    final isRetry = retryCurrentSlot || _data == null;
    final liveDur = _safeAudio()?.player.duration;
    final curTrack = _safeAudio()?.current;
    final liveDurSec = (liveDur != null &&
            liveDur.inSeconds > 10 &&
            curTrack != null &&
            lyricsTrackKey(curTrack) == key)
        ? liveDur.inMilliseconds / 1000.0
        : null;
    setState(() {
      _refreshing = true;
      _hasError = false;
    });
    try {
      final res = isRetry
          ? await fetchLyricsWithFallback(widget.track, refresh: true, alt: 0)
          : await cycleTrackLyricsProvider(
              widget.track,
              actualDurationSec: liveDurSec,
            );
      if (!mounted || _trackKey != key) return;
      final latest = peekCachedLyrics(widget.track) ?? res;
      final nextAlt = peekLyricsAlt(widget.track);
      if (latest != null) {
        final norm = _normalizeLrcIfNeeded(latest.$1);
        final contentChanged = norm != _data || latest.$2 != _sourceLabel;
        setState(() {
          if (contentChanged) {
            _applyNewLyricsData(norm, latest.$2, nextAlt);
          } else {
            _alt = nextAlt;
            _loading = false;
          }
        });
      } else {
        setState(() {
          _alt = nextAlt;
          _loading = false;
        });
      }
    } catch (_) {
      if (!mounted || _trackKey != key) return;
      setState(() {
        _loading = false;
        if (_data == null) _hasError = true;
      });
    } finally {
      if (mounted && _refreshing) {
        setState(() => _refreshing = false);
      }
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
          milliseconds: isReducedMotion ? 130 : (widget.stage ? 460 : 360),
        ),
        curve: isReducedMotion ? Curves.easeOutCubic : Curves.easeInOutSine,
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
                    child: PolyLiquidLoader(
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
        PopupMenuItem<_LyricsMenuAction>(
          value: _LyricsMenuAction.tempoSlower,
          enabled: _tempo > kMinLyricsTempo + 1e-6,
          height: 40,
          child: Row(
            children: [
              Icon(
                Icons.slow_motion_video_rounded,
                size: 17,
                color: _tempo > kMinLyricsTempo + 1e-6
                    ? cs.onSurface
                    : cs.onSurfaceVariant.withValues(alpha: 0.35),
              ),
              const SizedBox(width: 10),
              Expanded(child: Text(tr('Темп текста медленнее'))),
              const SizedBox(width: 10),
              Text(
                '−0.05×',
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
          value: _LyricsMenuAction.tempoFaster,
          enabled: _tempo < kMaxLyricsTempo - 1e-6,
          height: 40,
          child: Row(
            children: [
              Icon(
                Icons.speed_rounded,
                size: 17,
                color: _tempo < kMaxLyricsTempo - 1e-6
                    ? cs.onSurface
                    : cs.onSurfaceVariant.withValues(alpha: 0.35),
              ),
              const SizedBox(width: 10),
              Expanded(child: Text(tr('Темп текста быстрее'))),
              const SizedBox(width: 10),
              Text(
                '+0.05×',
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
        if ((_tempo - 1.0).abs() >= 1e-3)
          PopupMenuItem<_LyricsMenuAction>(
            value: _LyricsMenuAction.tempoReset,
            height: 40,
            child: Row(
              children: [
                Icon(Icons.restart_alt_rounded, size: 17, color: cs.primary),
                const SizedBox(width: 10),
                Expanded(child: Text(tr('Сбросить темп текста'))),
                const SizedBox(width: 10),
                Text(
                  '1.00×',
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
      case _LyricsMenuAction.tempoSlower:
        unawaited(_adjustTempo(-kLyricsTempoStep));
      case _LyricsMenuAction.tempoFaster:
        unawaited(_adjustTempo(kLyricsTempoStep));
      case _LyricsMenuAction.tempoReset:
        unawaited(_resetTempo());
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
    final hasTempo = hasSynced && (_tempo - 1.0).abs() >= 1e-3;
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
            tempoLabel: hasTempo ? formatLyricsTempo(_tempo) : null,
            onResetTempo: hasTempo ? () => unawaited(_resetTempo()) : null,
            onOpenMenu: (btnCtx) => _openLyricsMenu(btnCtx, l, badge),
          ),
        ),
      ],
    );
  }

  Widget _wrapStageEdgeFade(BuildContext context, Widget child) {
    if (!widget.stage || isAnimationsOff) return child;
    final glass = DesktopTokens.isGlass() || isLavaGlassPreset();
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
    return ValueListenableBuilder<bool>(
      valueListenable: _stageScrolling,
      child: child,
      builder: (context, scrolling, inner) => _ScrollAwareStageEdgeFade(
        bypass: scrolling,
        child: inner!,
      ),
    );
  }

  Widget _buildLineContent(
    BuildContext context,
    ThemeData theme,
    String rawText, {
    required int index,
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
    final fade = widget.stage && isSmoothMotion &&
        !MediaQuery.disableAnimationsOf(context);
    final color = active || fade ? baseColor : baseColor.withValues(alpha: inactiveAlpha);
    final fontSize = widget.stage
        ? 22.0
        : (widget.immersive ? 24.0 : 18.0);
    final trimmed = rawText.trim();
    final content = trimmed.isEmpty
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
            index: index,
            fontSize: fontSize,
            color: color,
            active: active,
            inactiveAlpha: fade ? 1.0 : inactiveAlpha,
            baseColor: baseColor,
          );
    if (!fade) return content;
    return AnimatedOpacity(
      opacity: active ? 1.0 : inactiveAlpha,
      duration: const Duration(milliseconds: 260),
      curve: Curves.easeInOutSine,
      child: content,
    );
  }

  Widget _buildMultiSubLines(
    BuildContext context,
    String trimmed, {
    required double fontSize,
    required Color color,
    required int index,
    required bool active,
    required double inactiveAlpha,
    required Color baseColor,
  }) {
    Widget highlight(String text, {required TextStyle style}) {
      final child = Text(text, style: style);
      if (!active) return child;
      return KaraokeText(
        player: audio.player,
        lines: _data!.synced,
        index: index,
        offsetSec: _offsetSec,
        tempo: _tempo,
        leadSec: 0.22,
        smooth: isSmoothMotion && !MediaQuery.disableAnimationsOf(context),
        child: child,
      );
    }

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
          duration: const Duration(milliseconds: 360),
          curve: Curves.easeInOutSine,
          child: highlight(subLines.first, style: style),
        );
      }
      return highlight(subLines.first, style: style);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        highlight(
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
            child: highlight(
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
      builder: (context, _, _) {
        final body = _buildBody(context);
        final data = _data;
        final status = timingStatusFor(widget.track);
        if (status == null || data == null || data.instrumental ||
            data.synced.isNotEmpty || _loading) {
          return body;
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ValueListenableBuilder<LyricTimingStatus>(
              valueListenable: status,
              builder: (context, phase, _) => _timingBar(context, phase),
            ),
            Expanded(child: body),
          ],
        );
      },
    );
  }

  Widget _timingBar(BuildContext context, LyricTimingStatus phase) {
    final busy = phase == LyricTimingStatus.waiting ||
        phase == LyricTimingStatus.recognizing;
    final label = switch (phase) {
      LyricTimingStatus.waiting => tr('Ожидание загрузки аудио'),
      LyricTimingStatus.recognizing => tr('Распознавание текста'),
      LyricTimingStatus.noMatch => tr('Недостаточно совпадений'),
      LyricTimingStatus.unavailable => tr('Аудио недоступно для распознавания'),
      _ => '',
    };
    if (label.isEmpty) return const SizedBox.shrink();
    final ink = widget.immersive ? Colors.white : Theme.of(context).colorScheme.onSurface;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Column(
        children: [
          Row(
            children: [
              Icon(Icons.graphic_eq_rounded, size: 16, color: ink),
              const SizedBox(width: 8),
              Expanded(child: Text(label,
                style: TextStyle(color: ink, fontSize: 13, fontWeight: FontWeight.w500))),
              if (!busy)
                IconButton(
                  tooltip: tr('Повторить'),
                  onPressed: () => ensureLyricTiming(widget.track, retry: true),
                  icon: Icon(Icons.refresh_rounded, size: 18, color: ink),
                ),
            ],
          ),
          if (busy) ...[
            const SizedBox(height: 8),
            LinearProgressIndicator(
              color: ink, backgroundColor: ink.withValues(alpha: .15),
              minHeight: 3, borderRadius: BorderRadius.circular(2),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildBody(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    if (_loading) {
      return Center(
        child: SizedBox.square(
          dimension: widget.stage ? 24 : 32,
          child: PolyLiquidLoader(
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
        key: ValueKey('plain|$_trackKey|$_renderEpoch'),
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
        return _wrapStageEdgeFade(
          context,
          NotificationListener<ScrollNotification>(
            onNotification: (n) {
              if (n is ScrollStartNotification) {
                _localScrolling = true;
                _syncStageScrolling();
              } else if (n is ScrollEndNotification) {
                _localScrolling = false;
                _syncStageScrolling();
              }
              return false;
            },
            child: scroll,
          ),
        );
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
        child: NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n is UserScrollNotification) {
              _userScrolledAt = DateTime.now();
            } else if (n is ScrollStartNotification) {
              _localScrolling = true;
              _syncStageScrolling();
            } else if (n is ScrollEndNotification) {
              _localScrolling = false;
              _syncStageScrolling();
            }
            return false;
          },
          child: SingleChildScrollView(
            key: ValueKey('synced|$_trackKey|$_renderEpoch'),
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
                    onTap: () {
                      tick();
                      final durMs = audio.player.duration?.inMilliseconds ??
                          (widget.track.durationSec * 1000).round();
                      final durSec = durMs / 1000.0;
                      var seekSec = lyricSeekTargetSec(
                        l.synced[i].timeSec,
                        offsetSec: _offsetSec,
                        tempo: _tempo,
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
                    builder: (context, hovered) => _buildLineContent(
                      context,
                      theme,
                      l.synced[i].text,
                      index: i,
                      active: cur >= 0 &&
                          (i == cur ||
                              (l.synced[i].timeSec - curTime).abs() <= 0.04),
                      passed: cur >= 0 && i < cur,
                      hovered: hovered,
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

enum _LyricsMenuAction {
  earlier,
  later,
  reset,
  tempoSlower,
  tempoFaster,
  tempoReset,
  cycle,
}

class _DiscreetLyricsCornerControl extends StatefulWidget {
  const _DiscreetLyricsCornerControl({
    required this.immersive,
    required this.refreshing,
    required this.offsetLabel,
    required this.onResetOffset,
    required this.tempoLabel,
    required this.onResetTempo,
    required this.onOpenMenu,
  });

  final bool immersive;
  final bool refreshing;
  final String? offsetLabel;
  final VoidCallback? onResetOffset;
  final String? tempoLabel;
  final VoidCallback? onResetTempo;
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
          if (widget.tempoLabel != null) ...[
            Tooltip(
              message: tr('Сбросить темп текста'),
              child: Material(
                color: cs.tertiary.withValues(alpha: active ? 0.24 : 0.16),
                borderRadius: BorderRadius.circular(999),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: widget.onResetTempo,
                  borderRadius: BorderRadius.circular(999),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 5,
                    ),
                    child: Text(
                      widget.tempoLabel!,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: widget.immersive ? Colors.white : cs.tertiary,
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
                                child: PolyLiquidLoader(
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

class _ScrollAwareStageEdgeFade extends SingleChildRenderObjectWidget {
  const _ScrollAwareStageEdgeFade({
    required this.bypass,
    required super.child,
  });

  final bool bypass;

  @override
  _RenderScrollAwareStageEdgeFade createRenderObject(BuildContext context) =>
      _RenderScrollAwareStageEdgeFade(bypass: bypass);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderScrollAwareStageEdgeFade renderObject,
  ) {
    renderObject.bypass = bypass;
  }
}

class _RenderScrollAwareStageEdgeFade extends RenderProxyBox {
  _RenderScrollAwareStageEdgeFade({required this._bypass});

  static const LinearGradient _edgeGradient = LinearGradient(
    begin: Alignment.topCenter,
    end: Alignment.bottomCenter,
    colors: [
      Colors.transparent,
      Colors.black,
      Colors.black,
      Colors.transparent,
    ],
    stops: [0.0, 0.08, 0.88, 1.0],
  );

  bool _bypass;
  bool get bypass => _bypass;
  set bypass(bool value) {
    if (_bypass == value) return;
    _bypass = value;
    markNeedsCompositingBitsUpdate();
    markNeedsPaint();
  }

  @override
  bool get alwaysNeedsCompositing => child != null && !_bypass;

  @override
  ShaderMaskLayer? get layer => super.layer as ShaderMaskLayer?;

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child == null) return;
    if (_bypass || size.isEmpty) {
      layer = null;
      context.paintChild(child!, offset);
      return;
    }
    layer ??= ShaderMaskLayer();
    layer!
      ..shader = _edgeGradient.createShader(Offset.zero & size)
      ..maskRect = offset & size
      ..blendMode = BlendMode.dstIn;
    context.pushLayer(layer!, super.paint, offset);
  }
}

class _SyncedLineRow extends StatefulWidget {
  const _SyncedLineRow({
    super.key,
    required this.active,
    required this.immersive,
    this.stage = false,
    required this.onTap,
    required this.builder,
  });

  final bool active;
  final bool immersive;
  final bool stage;
  final VoidCallback onTap;
  final Widget Function(BuildContext context, bool hovered) builder;

  @override
  State<_SyncedLineRow> createState() => _SyncedLineRowState();
}

class _SyncedLineRowState extends State<_SyncedLineRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: InkWell(
        onTap: widget.onTap,
        borderRadius: BorderRadius.circular(14),
        hoverColor: widget.immersive
            ? Colors.white.withValues(alpha: 0.08)
            : (widget.stage ? cs.onSurface.withValues(alpha: 0.04) : null),
        child: Padding(
          padding: EdgeInsets.fromLTRB(
            widget.stage ? 10 : 6,
            widget.stage ? 10 : (widget.immersive ? 10 : 6),
            widget.stage ? 22 : 8,
            widget.stage ? 10 : (widget.immersive ? 10 : 6),
          ),
          child: widget.builder(context, _hovered),
        ),
      ),
    );
  }
}
