// Flow-styled always-on-top desktop Mini-Player & Game Overlay (Windows/Linux).
//
// Strictly follows the Poly Music Flow design system (Flow Matrix #000000 /
// Flow Paper #F4F3EE, 1px hairline borders, crisp artwork & monochrome chrome):
// - Normal compact card (360x104): draggable anywhere, cover art, title/artist,
//   prev / play-pause / next, like, always-on-top & game-overlay toggles,
//   expand back to full window, and clickable hairline progress bar.
// - Game Overlay HUD (328x76): minimal translucent always-on-top strip designed
//   to stay visible over borderless-fullscreen games, with optional click-through
//   (toggleable via global hotkey Ctrl+Alt+O).
import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';

import '../art.dart' show artImage;
import '../audio.dart' show PolyAudioHandler;
import '../i18n.dart' show tr;
import '../main.dart' show audio;
import '../marquee.dart' show Marquee;
import '../player_extras.dart' show favoritesVersion;
import '../settings_page.dart' show tick;
import '../smart_wave.dart' show toggleTrackFavoriteWithWave;
import '../src/rust/api/core.dart' show Track;
import '../src/rust/api/library.dart' show isFavorite;
import 'desktop_hotkeys.dart' show GlobalHotkeyAction;
import 'win_platform_service.dart' show WinPlatformService;

PolyAudioHandler? _safeAudio() {
  try {
    return audio;
  } catch (_) {
    return null;
  }
}

class DesktopMiniPlayerView extends StatefulWidget {
  const DesktopMiniPlayerView({super.key});

  @override
  State<DesktopMiniPlayerView> createState() => _DesktopMiniPlayerViewState();
}

class _DesktopMiniPlayerViewState extends State<DesktopMiniPlayerView> {
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration?>? _durSub;
  StreamSubscription<MediaItem?>? _mediaSub;
  Duration _pos = Duration.zero;
  Duration? _dur;
  bool _liked = false;
  String? _likedKey;
  bool _hovered = false;

  @override
  void initState() {
    super.initState();
    favoritesVersion.addListener(_refreshLiked);
    _bindAudio();
  }

  void _bindAudio() {
    final h = _safeAudio();
    if (h == null) return;
    _pos = h.player.position;
    _dur = h.player.duration;
    _posSub = h.player.positionStream.listen((d) {
      if (!mounted) return;
      if ((d - _pos).inMilliseconds.abs() >= 250 || d == Duration.zero) {
        setState(() => _pos = d);
      }
    });
    _durSub = h.player.durationStream.listen((d) {
      if (!mounted) return;
      setState(() => _dur = d);
    });
    _mediaSub = h.mediaItem.listen((_) => _refreshLiked());
    _refreshLiked();
  }

  Future<void> _refreshLiked() async {
    final cur = _safeAudio()?.current;
    if (cur == null) {
      if (_liked && mounted) setState(() => _liked = false);
      _likedKey = null;
      return;
    }
    final key = '${cur.source}:${cur.id}';
    _likedKey = key;
    try {
      final fav = await isFavorite(source: cur.source, id: cur.id);
      if (mounted && _likedKey == key && fav != _liked) {
        setState(() => _liked = fav);
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    favoritesVersion.removeListener(_refreshLiked);
    _posSub?.cancel();
    _durSub?.cancel();
    _mediaSub?.cancel();
    super.dispose();
  }

  double _progressFrac(Track? track) {
    final durMs = (_dur != null && _dur! > Duration.zero)
        ? _dur!.inMilliseconds
        : ((track != null && track.durationSec > 0)
            ? (track.durationSec * 1000).round()
            : 0);
    if (durMs <= 0) return 0.0;
    return (_pos.inMilliseconds / durMs).clamp(0.0, 1.0);
  }

  @override
  Widget build(BuildContext context) {
    final winSvc = WinPlatformService.instance;
    final handler = _safeAudio();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final bg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final ink2 = isDark ? const Color(0xFF8E95A3) : const Color(0xFF6B6B73);
    final hairline = ink.withValues(alpha: isDark ? 0.14 : 0.14);

    return ListenableBuilder(
      listenable: Listenable.merge([
        winSvc.miniPlayerGameMode,
        winSvc.miniPlayerAlwaysOnTop,
        winSvc.miniPlayerClickThrough,
        winSvc.globalHotkeyBindings,
      ]),
      builder: (context, _) {
        final gameMode = winSvc.miniPlayerGameMode.value;
        final alwaysOnTop = winSvc.miniPlayerAlwaysOnTop.value;
        final clickThrough = winSvc.miniPlayerClickThrough.value;
        final ctCombo = winSvc
            .globalHotkeyBindings
            .value[GlobalHotkeyAction.toggleMiniPlayerClickThrough];
        final ctHint = ctCombo?.label ?? 'Ctrl + Alt + O';

        return Material(
          color: bg,
          child: MouseRegion(
            onEnter: (_) => setState(() => _hovered = true),
            onExit: (_) => setState(() => _hovered = false),
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onPanStart: (_) => unawaited(winSvc.startWindowDrag()),
              onDoubleTap: () => unawaited(winSvc.setMiniPlayerMode(false)),
              child: Container(
                decoration: BoxDecoration(
                  color: bg,
                  border: Border.all(
                    color: clickThrough
                        ? ink.withValues(alpha: 0.28)
                        : hairline,
                    width: 1,
                  ),
                ),
                child: StreamBuilder<MediaItem?>(
                  stream: handler?.mediaItem,
                  initialData: handler?.mediaItem.valueOrNull,
                  builder: (context, mediaSnap) {
                    final item = mediaSnap.data;
                    final track = handler?.current;
                    final title =
                        item?.title ?? track?.title ?? 'Poly Music';
                    final artist = item?.artist ??
                        track?.artist ??
                        tr('Ничего не играет');
                    final artUrl =
                        item?.artUri?.toString() ?? track?.artwork;
                    final frac = _progressFrac(track);

                    return StreamBuilder<PlaybackState>(
                      stream: handler?.playbackState,
                      initialData: handler?.playbackState.valueOrNull,
                      builder: (context, pbSnap) {
                        final playing = pbSnap.data?.playing ??
                            handler?.player.playing ??
                            false;

                        if (gameMode) {
                          return _buildGameHud(
                            ink: ink,
                            ink2: ink2,
                            isDark: isDark,
                            title: title,
                            artist: artist,
                            artUrl: artUrl,
                            playing: playing,
                            frac: frac,
                            clickThrough: clickThrough,
                            ctHint: ctHint,
                            handler: handler,
                            winSvc: winSvc,
                          );
                        }

                        return _buildStandardCard(
                          ink: ink,
                          ink2: ink2,
                          isDark: isDark,
                          title: title,
                          artist: artist,
                          artUrl: artUrl,
                          track: track,
                          playing: playing,
                          frac: frac,
                          alwaysOnTop: alwaysOnTop,
                          handler: handler,
                          winSvc: winSvc,
                        );
                      },
                    );
                  },
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildCover(String? artUrl, double size, Color ink, bool isDark) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: SizedBox(
        width: size,
        height: size,
        child: artUrl != null && artUrl.isNotEmpty
            ? artImage(artUrl, size: size)
            : Container(
                color: ink.withValues(alpha: isDark ? 0.08 : 0.07),
                child: Icon(
                  Icons.music_note_rounded,
                  size: size * 0.44,
                  color: ink.withValues(alpha: 0.45),
                ),
              ),
      ),
    );
  }

  Widget _buildStandardCard({
    required Color ink,
    required Color ink2,
    required bool isDark,
    required String title,
    required String artist,
    required String? artUrl,
    required Track? track,
    required bool playing,
    required double frac,
    required bool alwaysOnTop,
    required PolyAudioHandler? handler,
    required WinPlatformService winSvc,
  }) {
    final ctaBg = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF141416);
    final ctaFg = isDark ? const Color(0xFF000000) : const Color(0xFFFFFFFF);

    return Column(
      children: [
        Expanded(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 8, 4),
            child: Row(
              children: [
                _buildCover(artUrl, 64, ink, isDark),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Marquee(
                              title,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w700,
                                color: ink,
                                height: 1.15,
                              ),
                            ),
                          ),
                          const SizedBox(width: 4),
                          _MiniIconBtn(
                            tooltip: alwaysOnTop
                                ? tr('Поверх всех окон: вкл')
                                : tr('Поверх всех окон: выкл'),
                            icon: Icons.push_pin_rounded,
                            size: 14,
                            color: alwaysOnTop
                                ? ink
                                : ink2.withValues(alpha: 0.55),
                            onTap: () => unawaited(
                              winSvc.setMiniPlayerAlwaysOnTop(!alwaysOnTop),
                            ),
                          ),
                          _MiniIconBtn(
                            tooltip: tr('Игровой оверлей'),
                            icon: Icons.sports_esports_rounded,
                            size: 14.5,
                            color: ink2,
                            onTap: () => unawaited(
                              winSvc.setMiniPlayerGameMode(true),
                            ),
                          ),
                          _MiniIconBtn(
                            tooltip: tr('Вернуть полное окно'),
                            icon: Icons.open_in_full_rounded,
                            size: 14,
                            color: ink2,
                            onTap: () => unawaited(
                              winSvc.setMiniPlayerMode(false),
                            ),
                          ),
                          _MiniIconBtn(
                            tooltip: tr('Скрыть в трей'),
                            icon: Icons.close_rounded,
                            size: 15,
                            color: ink2,
                            onTap: () => unawaited(winSvc.hideToTray()),
                          ),
                        ],
                      ),
                      const SizedBox(height: 1),
                      Text(
                        artist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.8,
                          color: ink2,
                          height: 1.15,
                        ),
                      ),
                      const SizedBox(height: 5),
                      Row(
                        children: [
                          _MiniIconBtn(
                            tooltip: tr('Предыдущий трек'),
                            icon: Icons.skip_previous_rounded,
                            size: 20,
                            color: ink,
                            onTap: () {
                              tick();
                              unawaited(handler?.skipToPrevious());
                            },
                          ),
                          const SizedBox(width: 6),
                          GestureDetector(
                            onTap: () {
                              tick();
                              if (playing) {
                                unawaited(handler?.pause());
                              } else {
                                unawaited(handler?.play());
                              }
                            },
                            child: MouseRegion(
                              cursor: SystemMouseCursors.click,
                              child: Container(
                                width: 28,
                                height: 28,
                                decoration: BoxDecoration(
                                  color: ctaBg,
                                  shape: BoxShape.circle,
                                ),
                                child: Icon(
                                  playing
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded,
                                  size: 18,
                                  color: ctaFg,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          _MiniIconBtn(
                            tooltip: tr('Следующий трек'),
                            icon: Icons.skip_next_rounded,
                            size: 20,
                            color: ink,
                            onTap: () {
                              tick();
                              unawaited(handler?.skipToNext());
                            },
                          ),
                          const Spacer(),
                          if (track != null)
                            _MiniIconBtn(
                              tooltip: _liked
                                  ? tr('Убрать из любимого')
                                  : tr('В любимое'),
                              icon: _liked
                                  ? Icons.favorite_rounded
                                  : Icons.favorite_border_rounded,
                              size: 17,
                              color: _liked ? ink : ink2,
                              onTap: () async {
                                tick();
                                await toggleTrackFavoriteWithWave(track);
                                favoritesVersion.value++;
                                unawaited(_refreshLiked());
                              },
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
        _buildHairlineScrubber(
          frac: frac,
          ink: ink,
          track: track,
          handler: handler,
          interactive: true,
        ),
      ],
    );
  }

  Widget _buildGameHud({
    required Color ink,
    required Color ink2,
    required bool isDark,
    required String title,
    required String artist,
    required String? artUrl,
    required bool playing,
    required double frac,
    required bool clickThrough,
    required String ctHint,
    required PolyAudioHandler? handler,
    required WinPlatformService winSvc,
  }) {
    return Column(
      children: [
        Expanded(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 8, 4),
            child: Row(
              children: [
                _buildCover(artUrl, 46, ink, isDark),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Marquee(
                        title,
                        style: TextStyle(
                          fontSize: 12.8,
                          fontWeight: FontWeight.w700,
                          color: ink,
                          height: 1.15,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              artist,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 11.2, color: ink2),
                            ),
                          ),
                          if (clickThrough) ...[
                            const SizedBox(width: 6),
                            Text(
                              ctHint,
                              style: TextStyle(
                                fontSize: 9.5,
                                fontWeight: FontWeight.w600,
                                color: ink.withValues(alpha: 0.45),
                              ),
                            ),
                          ],
                        ],
                      ),
                    ],
                  ),
                ),
                if (!clickThrough) ...[
                  const SizedBox(width: 4),
                  _MiniIconBtn(
                    tooltip: playing ? tr('Пауза') : tr('Играть'),
                    icon: playing
                        ? Icons.pause_rounded
                        : Icons.play_arrow_rounded,
                    size: 18,
                    color: ink,
                    onTap: () {
                      if (playing) {
                        unawaited(handler?.pause());
                      } else {
                        unawaited(handler?.play());
                      }
                    },
                  ),
                  _MiniIconBtn(
                    tooltip: tr('Следующий трек'),
                    icon: Icons.skip_next_rounded,
                    size: 18,
                    color: ink,
                    onTap: () => unawaited(handler?.skipToNext()),
                  ),
                  if (_hovered) ...[
                    _MiniIconBtn(
                      tooltip:
                          '${tr('Сквозные клики')} ($ctHint)',
                      icon: Icons.mouse_outlined,
                      size: 14.5,
                      color: ink2,
                      onTap: () => unawaited(
                        winSvc.setMiniPlayerClickThrough(true),
                      ),
                    ),
                    _MiniIconBtn(
                      tooltip: tr('Обычный мини-плеер'),
                      icon: Icons.tune_rounded,
                      size: 14.5,
                      color: ink2,
                      onTap: () => unawaited(
                        winSvc.setMiniPlayerGameMode(false),
                      ),
                    ),
                    _MiniIconBtn(
                      tooltip: tr('Вернуть полное окно'),
                      icon: Icons.open_in_full_rounded,
                      size: 14,
                      color: ink2,
                      onTap: () => unawaited(
                        winSvc.setMiniPlayerMode(false),
                      ),
                    ),
                  ],
                ],
              ],
            ),
          ),
        ),
        _buildHairlineScrubber(
          frac: frac,
          ink: ink,
          track: handler?.current,
          handler: handler,
          interactive: !clickThrough,
        ),
      ],
    );
  }

  Widget _buildHairlineScrubber({
    required double frac,
    required Color ink,
    required Track? track,
    required PolyAudioHandler? handler,
    required bool interactive,
  }) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        void seekAt(double dx) {
          if (!interactive || w <= 0 || handler == null) return;
          final durMs = (_dur != null && _dur! > Duration.zero)
              ? _dur!.inMilliseconds
              : ((track != null && track.durationSec > 0)
                  ? (track.durationSec * 1000).round()
                  : 0);
          if (durMs <= 0) return;
          final targetMs = ((dx / w).clamp(0.0, 1.0) * durMs).round();
          unawaited(handler.seek(Duration(milliseconds: targetMs)));
        }

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: interactive ? (d) => seekAt(d.localPosition.dx) : null,
          onHorizontalDragUpdate:
              interactive ? (d) => seekAt(d.localPosition.dx) : null,
          child: SizedBox(
            height: interactive ? 8 : 3,
            child: Align(
              alignment: Alignment.bottomCenter,
              child: Container(
                height: interactive && _hovered ? 3.5 : 2.5,
                color: ink.withValues(alpha: 0.12),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: FractionallySizedBox(
                    widthFactor: frac.clamp(0.0, 1.0),
                    child: Container(color: ink),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _MiniIconBtn extends StatefulWidget {
  const _MiniIconBtn({
    required this.tooltip,
    required this.icon,
    required this.size,
    required this.color,
    required this.onTap,
  });

  final String tooltip;
  final IconData icon;
  final double size;
  final Color color;
  final VoidCallback onTap;

  @override
  State<_MiniIconBtn> createState() => _MiniIconBtnState();
}

class _MiniIconBtnState extends State<_MiniIconBtn> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: widget.tooltip,
      waitDuration: const Duration(milliseconds: 500),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: Container(
            width: 24,
            height: 24,
            decoration: BoxDecoration(
              color: _hovered
                  ? widget.color.withValues(alpha: 0.12)
                  : Colors.transparent,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Center(
              child: Icon(widget.icon, size: widget.size, color: widget.color),
            ),
          ),
        ),
      ),
    );
  }
}
