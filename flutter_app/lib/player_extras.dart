// Player additions: the like button and the «Далее / Текст / Похожие» tabs.
import 'dart:async';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import 'poly_liquid_loader.dart' show PolyLiquidLoader;

import 'artist_page.dart' show downloadsVersion, isDownloading, downloadTrack, removeTrackDownload;
import 'confirm_dialog.dart';
import 'desktop/desktop_dialogs.dart' show showDesktopEqualizerDialog;
import 'desktop/desktop_theme_tokens.dart' show DesktopNavScope;
import 'eq_ui.dart' show PolyEqualizerPanel;
import 'i18n.dart';
import 'lava_glass.dart' show LavaGlassPalette;
import 'poly_minimal_icons.dart' show PolyIconKind, PolyMinimalIcon;
import 'theme.dart' show isDualAccentPreset, isFlowSurfacePreset, isLavaGlassPreset;
import 'karaoke_text.dart';
import 'lyric_hit.dart'
    show
        LyricsData,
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
        peekCachedLyrics,
        peekLyricsAlt,
        peekLyricsOffset,
        peekLyricsTempo,
        realignCachedLyricsWithDuration,
        setLyricsOffset,
        setLyricsTempo,
        snapLyricsTempo;
import 'main.dart' show audio, TrackGroup, WavyScrubber;
import 'offline_manager.dart' show OfflineManager;
import 'responsive.dart';
import 'settings_page.dart' show tick;
import 'smart_wave.dart' show smartWave, toggleTrackFavoriteWithWave;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart';

/// Bumped on every like/unlike, so lists showing favourites refresh.
final favoritesVersion = ValueNotifier<int>(0);

/// Download / downloading / downloaded (tap again: remove the download).
class DownloadButton extends StatefulWidget {
  const DownloadButton({
    super.key,
    required this.track,
    this.size,
    this.keepSlot = false,
  });
  final Track? track;
  final double? size;
  /// Keeps a symmetric box in transport bars even for local/null tracks so Play/Pause stays centered.
  final bool keepSlot;

  @override
  State<DownloadButton> createState() => _DownloadButtonState();
}

class _DownloadButtonState extends State<DownloadButton> {
  bool _downloaded = false;
  String? _activeKey;

  static String? _keyFor(Track? t) =>
      (t == null || t.source == 'local') ? null : '${t.source}:${t.id}';

  @override
  void initState() {
    super.initState();
    downloadsVersion.addListener(_onDownloadsChanged);
    _syncStatus(forceRebuild: false);
  }

  @override
  void didUpdateWidget(covariant DownloadButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_keyFor(oldWidget.track) != _keyFor(widget.track)) {
      _syncStatus(forceRebuild: false);
    }
  }

  @override
  void dispose() {
    downloadsVersion.removeListener(_onDownloadsChanged);
    super.dispose();
  }

  void _onDownloadsChanged() {
    if (!mounted) return;
    _syncStatus(forceRebuild: true);
  }

  void _syncStatus({required bool forceRebuild}) {
    final key = _keyFor(widget.track);
    _activeKey = key;
    if (key == null) {
      if (_downloaded && mounted) {
        setState(() => _downloaded = false);
      } else {
        _downloaded = false;
      }
      return;
    }
    final cached = OfflineManager.instance.peekDownloadedKeys();
    if (cached != null) {
      final next = cached.contains(key);
      if (forceRebuild || next != _downloaded) {
        if (mounted) {
          setState(() => _downloaded = next);
        } else {
          _downloaded = next;
        }
      }
      return;
    }
    if (forceRebuild && mounted) {
      // Rebuild immediately so `isDownloading(t)` spinner reacts without waiting for FFI.
      setState(() {});
    }
    unawaited(OfflineManager.instance.getDownloadedKeys().then((keys) {
      if (!mounted || _activeKey != key) return;
      final next = keys.contains(key);
      if (next != _downloaded) {
        setState(() => _downloaded = next);
      }
    }).catchError((_) {}));
  }

  @override
  Widget build(BuildContext context) {
    final layout = ScreenLayout.of(context);
    final dim = widget.size ?? layout.iconTapSize;
    final t = widget.track;
    if (t == null || t.source == 'local') {
      return widget.keepSlot ? SizedBox.square(dimension: dim) : const SizedBox.shrink();
    }
    final btnStyle = layout.compactIconButtonStyle(size: dim);
    final icoSize = (dim * 0.56).clamp(20.0, 24.0);
    if (isDownloading(t)) {
      return SizedBox.square(
        dimension: dim,
        child: const Center(
          child: SizedBox.square(
            dimension: 20,
            child: PolyLiquidLoader(strokeWidth: 2.5),
          ),
        ),
      );
    }
    return _downloaded
        ? IconButton(
            style: btnStyle,
            iconSize: icoSize,
            tooltip: tr('Удалить загрузку'),
            onPressed: () async {
              if (!await showPolyConfirmDialog(
                context,
                title: tr('Удалить загрузку?'),
                message: tr('Трек «{t}» останется в медиатеке, но без интернета играть не будет.').replaceAll('{t}', t.title),
              )) {
                return;
              }
              await removeTrackDownload(t);
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('Загрузка удалена'))));
              }
            },
            icon: Icon(
              Icons.download_done_rounded,
              color: isFlowSurfacePreset()
                  ? (Theme.of(context).brightness == Brightness.dark
                      ? Colors.white
                      : const Color(0xFF101012))
                  : Theme.of(context).colorScheme.primary,
            ),
          )
        : IconButton(
            style: btnStyle,
            iconSize: icoSize,
            tooltip: tr('Скачать'),
            onPressed: () => downloadTrack(context, t),
            icon: Icon(Icons.download_rounded, color: Theme.of(context).colorScheme.onSurfaceVariant),
          );
  }
}

class LikeButton extends StatefulWidget {
  const LikeButton({
    super.key,
    required this.track,
    this.iconSize,
    this.buttonSize,
  });
  final Track? track;
  final double? iconSize;
  final double? buttonSize;
  @override
  State<LikeButton> createState() => _LikeButtonState();
}

class _LikeButtonState extends State<LikeButton> with SingleTickerProviderStateMixin {
  bool liked = false;
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 480),
  );
  late final Animation<double> _pulseScale = TweenSequence<double>([
    TweenSequenceItem(tween: Tween(begin: 1.0, end: 1.34).chain(CurveTween(curve: Curves.easeOut)), weight: 28),
    TweenSequenceItem(tween: Tween(begin: 1.34, end: 1.0).chain(CurveTween(curve: Curves.elasticOut)), weight: 72),
  ]).animate(_pulse);

  @override
  void initState() {
    super.initState();
    favoritesVersion.addListener(_onFavChanged);
    _load();
  }

  @override
  void dispose() {
    favoritesVersion.removeListener(_onFavChanged);
    _pulse.dispose();
    super.dispose();
  }

  void _onFavChanged() {
    if (mounted) _load();
  }

  @override
  void didUpdateWidget(LikeButton old) {
    super.didUpdateWidget(old);
    if (old.track?.source != widget.track?.source ||
        old.track?.id != widget.track?.id ||
        old.track?.url != widget.track?.url) {
      _load();
    }
  }

  Future<void> _load() async {
    final t = widget.track;
    if (t == null) {
      if (mounted && liked) setState(() => liked = false);
      return;
    }
    try {
      final v = await isFavorite(source: t.source, id: t.id);
      if (!mounted) return;
      final cur = widget.track;
      if (cur == null || cur.source != t.source || cur.id != t.id) return;
      if (v != liked) setState(() => liked = v);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final s = Theme.of(context).colorScheme;
    final layout = ScreenLayout.of(context);
    final icoSize = widget.iconSize ?? (layout.isUltraCompact ? 24.0 : (layout.isCompact ? 26.0 : 28.0));
    final btnDim = widget.buttonSize ?? layout.iconTapSize;
    return IconButton(
      style: layout.compactIconButtonStyle(size: btnDim),
      iconSize: icoSize,
      tooltip: liked ? tr('Убрать из любимого') : tr('В любимые'),
      onPressed: widget.track == null
          ? null
          : () async {
              final track = widget.track;
              if (track == null) return;
              tick();
              final want = !liked;
              setState(() => liked = want); // at once; the database catches up
              if (want) _pulse.forward(from: 0);
              try {
                final v = await toggleTrackFavoriteWithWave(track);
                favoritesVersion.value++;
                if (v) {
                  unawaited(OfflineManager.instance.onTrackAddedToFavorites(track));
                }
                if (!mounted) return;
                final cur = widget.track;
                if (cur != null && cur.source == track.source && cur.id == track.id && v != want) {
                  setState(() => liked = v);
                }
              } catch (_) {
                if (!mounted) return;
                final cur = widget.track;
                if (cur != null && cur.source == track.source && cur.id == track.id) {
                  setState(() => liked = !want);
                }
              }
            },
      icon: ScaleTransition(
        scale: _pulseScale,
        child: AnimatedSwitcher(
          duration: const Duration(milliseconds: 220),
          switchInCurve: Curves.elasticOut,
          switchOutCurve: Curves.easeInCubic,
          transitionBuilder: (c, a) => ScaleTransition(scale: a, child: c),
          child: Icon(
            liked ? Icons.favorite_rounded : Icons.favorite_border_rounded,
            key: ValueKey(liked),
            color: liked
                ? (isFlowSurfacePreset()
                    ? const Color(0xFFEF4444)
                    : (isDualAccentPreset() ? s.tertiary : s.primary))
                : s.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

class PlayerTabs extends StatefulWidget {
  const PlayerTabs({
    super.key,
    this.initialTab = 0,
    this.tabController,
    this.dockStyle = false,
    this.lyricsCornerSlot,
  });
  final int initialTab;
  final ValueNotifier<int>? tabController;
  final bool dockStyle;
  final ValueNotifier<WidgetBuilder?>? lyricsCornerSlot;
  @override
  State<PlayerTabs> createState() => _PlayerTabsState();
}

class _PlayerTabsState extends State<PlayerTabs> {
  late int tab = (widget.tabController?.value ?? widget.initialTab).clamp(0, 2);

  @override
  void initState() {
    super.initState();
    widget.tabController?.addListener(_onExternalTab);
  }

  void _clearLyricsCornerSlotDeferred() {
    final slot = widget.lyricsCornerSlot;
    if (slot == null) return;
    final prev = slot.value;
    if (prev == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (identical(slot.value, prev)) {
        slot.value = null;
      }
    });
  }

  void _onExternalTab() {
    final next = (widget.tabController?.value ?? tab).clamp(0, 2);
    if (next == tab) return;
    if (next != 1) _clearLyricsCornerSlotDeferred();
    if (mounted) setState(() => tab = next);
  }

  @override
  void didUpdateWidget(covariant PlayerTabs oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.tabController != widget.tabController) {
      oldWidget.tabController?.removeListener(_onExternalTab);
      widget.tabController?.addListener(_onExternalTab);
    }
    if (oldWidget.initialTab != widget.initialTab && widget.tabController == null) {
      tab = widget.initialTab.clamp(0, 2);
      if (tab != 1) _clearLyricsCornerSlotDeferred();
    }
  }

  @override
  void dispose() {
    widget.tabController?.removeListener(_onExternalTab);
    _clearLyricsCornerSlotDeferred();
    super.dispose();
  }

  void _selectTab(int next) {
    if (next == tab) return;
    tick();
    if (next != 1) _clearLyricsCornerSlotDeferred();
    widget.tabController?.value = next;
    setState(() => tab = next);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final content = StreamBuilder<MediaItem?>(
      stream: audio.mediaItem,
      initialData: audio.mediaItem.value,
      builder: (context, _) {
        final t = audio.current;
        if (t == null) {
          _clearLyricsCornerSlotDeferred();
          return const SizedBox.shrink();
        }
        return AnimatedSize(
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 240),
            switchInCurve: Curves.easeOutCubic,
            switchOutCurve: Curves.easeInCubic,
            child: switch (tab) {
              0 => _Queue(key: ValueKey('q${t.url}')),
              1 => _Lyrics(
                  key: ValueKey('l${t.url}'),
                  track: t,
                  cornerSlot: widget.lyricsCornerSlot,
                ),
              _ => _Similar(key: ValueKey('s${t.url}'), track: t),
            },
          ),
        );
      },
    );

    if (!widget.dockStyle) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PillSwitch(
            items: [
              (Icons.queue_music_rounded, tr('Далее')),
              (Icons.lyrics_rounded, tr('Текст')),
              (Icons.radio_rounded, tr('Похожие')),
            ],
            selected: tab,
            onChanged: _selectTab,
          ),
          const SizedBox(height: 14),
          content,
        ],
      );
    }

    // Flow Surface: pure OLED #000000 / Flow Paper #F4F3EE hairline 2px-underline tabs
    if (isFlowSurfacePreset()) {
      final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
      final ink2 = ink.withValues(alpha: isDark ? 0.50 : 0.56);
      final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.10);

      Widget flowTab(String label, int idx) {
        final active = tab == idx;
        return InkWell(
          onTap: () => _selectTab(idx),
          splashFactory: NoSplash.splashFactory,
          highlightColor: Colors.transparent,
          child: Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                    letterSpacing: -0.15,
                    color: active ? ink : ink2,
                  ),
                ),
                const SizedBox(height: 8),
                AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  curve: Curves.easeOutCubic,
                  height: 2,
                  width: active ? 26 : 0,
                  decoration: BoxDecoration(
                    color: ink,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ],
            ),
          ),
        );
      }

      return Container(
        padding: const EdgeInsets.only(top: 10),
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: hairline, width: 1)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            ClampedTextScale.chrome(
              child: Container(
                decoration: BoxDecoration(
                  border: Border(bottom: BorderSide(color: hairline, width: 1)),
                ),
                child: Row(
                  children: [
                    flowTab(tr('Далее'), 0),
                    const SizedBox(width: 18),
                    flowTab(tr('Текст'), 1),
                    const SizedBox(width: 18),
                    flowTab(tr('Похожие'), 2),
                    const Spacer(),
                    StreamBuilder<MediaItem?>(
                      stream: audio.mediaItem,
                      initialData: audio.mediaItem.valueOrNull,
                      builder: (context, _) => DownloadButton(
                        track: audio.current,
                        size: 32,
                        keepSlot: false,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),
            content,
          ],
        ),
      );
    }

    // Yandex-inspired sleek peeking smoked-glass bottom dock:
    // clean 2-tab «Далее | Похожие» switcher + discrete Download icon,
    // seamlessly flipping to Lyrics whenever the center `T≡` pill is tapped.
    final dockBg = isDark
        ? Colors.white.withValues(alpha: 0.065)
        : cs.surfaceContainerHighest.withValues(alpha: 0.72);
    final dockBorder = isDark
        ? Colors.white.withValues(alpha: 0.095)
        : cs.outlineVariant.withValues(alpha: 0.35);

    Widget dockChip({
      required IconData icon,
      required String label,
      required bool active,
      required VoidCallback onTap,
    }) {
      final fg = active
          ? (isDark ? Colors.white : cs.onSurface)
          : (isDark ? Colors.white.withValues(alpha: 0.56) : cs.onSurfaceVariant);
      return Expanded(
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(14),
            onTap: onTap,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeOutCubic,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
              decoration: BoxDecoration(
                color: active
                    ? (isDark
                        ? Colors.white.withValues(alpha: 0.13)
                        : cs.surface.withValues(alpha: 0.90))
                    : Colors.transparent,
                borderRadius: BorderRadius.circular(14),
              ),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(icon, size: 17, color: fg),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: active ? FontWeight.w700 : FontWeight.w600,
                        color: fg,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 14),
      decoration: BoxDecoration(
        color: dockBg,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: dockBorder, width: 0.85),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ClampedTextScale.chrome(
            child: Row(
              children: [
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.all(3),
                    decoration: BoxDecoration(
                      color: isDark
                          ? Colors.black.withValues(alpha: 0.22)
                          : cs.surfaceContainerHigh.withValues(alpha: 0.55),
                      borderRadius: BorderRadius.circular(17),
                    ),
                    child: Row(
                      children: [
                        dockChip(
                          icon: Icons.queue_music_rounded,
                          label: tr('Далее'),
                          active: tab == 0,
                          onTap: () => _selectTab(0),
                        ),
                        const SizedBox(width: 4),
                        dockChip(
                          icon: Icons.radio_rounded,
                          label: tr('Похожие'),
                          active: tab == 2,
                          onTap: () => _selectTab(2),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                StreamBuilder<MediaItem?>(
                  stream: audio.mediaItem,
                  initialData: audio.mediaItem.valueOrNull,
                  builder: (context, _) => DownloadButton(
                    track: audio.current,
                    size: 36,
                    keepSlot: false,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          content,
        ],
      ),
    );
  }
}

class _Queue extends StatelessWidget {
  const _Queue({super.key});
  @override
  Widget build(BuildContext context) => StreamBuilder<List<MediaItem>>(
        stream: audio.queue,
        initialData: audio.queue.valueOrNull,
        builder: (context, _) {
          final i = audio.player.currentIndex ?? 0;
          final rest = audio.tracks.skip(i + 1).take(30).toList();
          if (rest.isEmpty) {
            if (isFlowSurfacePreset()) {
              return const _FlowEmptyQueueCard();
            }
            return _Note(tr('Очередь закончилась'));
          }
          return TrackGroup(
            tracks: rest,
            onPlay: (k) async {
              await audio.skipToQueueItem(i + 1 + k);
              if (!audio.player.playing) {
                if (audio.room != null) {
                  unawaited(audio.player.play());
                } else {
                  unawaited(audio.play());
                }
              }
            },
          );
        },
      );
}

class _FlowEmptyQueueCard extends StatefulWidget {
  const _FlowEmptyQueueCard();
  @override
  State<_FlowEmptyQueueCard> createState() => _FlowEmptyQueueCardState();
}

class _FlowEmptyQueueCardState extends State<_FlowEmptyQueueCard> {
  bool _starting = false;

  Future<void> _startWave() async {
    if (_starting) return;
    tick();
    setState(() => _starting = true);
    try {
      final list = await smartWave();
      if (list.isNotEmpty) {
        await audio.playList(list, 0, more: smartWave, wave: true);
      }
    } catch (_) {
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final ctaFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 22, horizontal: 16),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            PolyMinimalIcon(
              PolyIconKind.queue,
              size: 26,
              color: ink.withValues(alpha: 0.34),
            ),
            const SizedBox(height: 8),
            Text(
              tr('Очередь пуста'),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
                color: ink.withValues(alpha: 0.56),
              ),
            ),
            const SizedBox(height: 12),
            Material(
              color: ink,
              shape: const StadiumBorder(),
              clipBehavior: Clip.antiAlias,
              child: InkWell(
                onTap: _starting ? null : _startWave,
                child: SizedBox(
                  height: 36,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 17),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (_starting)
                          SizedBox.square(
                            dimension: 14,
                            child: PolyLiquidLoader(strokeWidth: 2, color: ctaFg),
                          )
                        else
                          Icon(Icons.play_arrow_rounded, size: 17, color: ctaFg),
                        const SizedBox(width: 6),
                        Text(
                          tr('Моя волна'),
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: ctaFg,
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
    );
  }
}

class _Similar extends StatefulWidget {
  const _Similar({super.key, required this.track});
  final Track track;
  @override
  State<_Similar> createState() => _SimilarState();
}

class _SimilarState extends State<_Similar> {
  late final Future<List<Track>> list = related(source: widget.track.source, id: widget.track.id);
  @override
  Widget build(BuildContext context) => FutureBuilder<List<Track>>(
        future: list,
        builder: (context, snap) {
          if (snap.connectionState != ConnectionState.done) return const _Loading();
          final l = snap.data ?? const <Track>[];
          if (l.isEmpty) return _Note(tr('Похожих не нашлось'));
          return TrackGroup(tracks: l);
        },
      );
}

enum _MobileLyricsMenuAction {
  earlier,
  later,
  reset,
  tempoSlower,
  tempoFaster,
  tempoReset,
  cycle,
}

class _Lyrics extends StatefulWidget {
  const _Lyrics({super.key, required this.track, this.cornerSlot});
  final Track track;
  final ValueNotifier<WidgetBuilder?>? cornerSlot;
  @override
  State<_Lyrics> createState() => _LyricsState();
}

class _LyricsState extends State<_Lyrics> {
  final Map<int, GlobalKey> _lineKeys = {};
  int _lastCur = -1;
  int _activeCur = -1;
  StreamSubscription<Duration>? _posSub;
  StreamSubscription<Duration?>? _durSub;
  DateTime _userScrolledAt = DateTime.fromMillisecondsSinceEpoch(0);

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

  GlobalKey _keyFor(int i) => _lineKeys.putIfAbsent(i, () => GlobalKey());

  void _scrollToCueNow(int cur, {bool instant = false}) {
    if (cur < 0) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _activeCur != cur) return;
      final lineCtx = _lineKeys[cur]?.currentContext;
      if (lineCtx != null) {
        Scrollable.ensureVisible(
          lineCtx,
          alignment: 0.35,
          duration: instant ? Duration.zero : const Duration(milliseconds: 420),
          curve: Curves.easeOutCubic,
        );
      }
    });
  }

  void _applyNewLyricsData(
    LyricsData? nextData,
    String? nextLabel,
    int nextAlt, {
    bool scrollToActive = true,
  }) {
    _lineKeys.clear();
    _lastCur = -1;
    _activeCur = -1;
    _userScrolledAt = DateTime.fromMillisecondsSinceEpoch(0);
    _renderEpoch++;
    _data = nextData;
    _sourceLabel = nextLabel;
    _alt = nextAlt;
    _loading = false;
    _hasError = false;
    _syncActiveCue(allowScroll: false, triggerSetState: false);
    if (scrollToActive && nextData != null && nextData.synced.isNotEmpty && _activeCur >= 0) {
      _scrollToCueNow(_activeCur, instant: true);
    }
  }

  void _syncActiveCue({
    Duration? pos,
    bool allowScroll = true,
    bool triggerSetState = true,
  }) {
    final l = _data;
    if (l == null || l.synced.isEmpty) {
      if (_activeCur != -1) {
        _activeCur = -1;
        _lastCur = -1;
        if (triggerSetState && mounted) setState(() {});
      }
      return;
    }
    final p = pos ?? audio.player.position;
    final cur = findActiveLyricIndex(
      l.synced,
      p.inMilliseconds / 1000.0,
      offsetSec: _offsetSec,
      tempo: _tempo,
      leadSec: 0.20,
    );
    if (cur == _activeCur) return;
    final prev = _lastCur;
    _activeCur = cur;
    _lastCur = cur;
    if (triggerSetState && mounted) {
      setState(() {});
    }
    if (allowScroll &&
        cur >= 0 &&
        prev >= 0 &&
        DateTime.now().difference(_userScrolledAt) > const Duration(seconds: 3)) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final lineCtx = _lineKeys[cur]?.currentContext;
        if (lineCtx != null) {
          Scrollable.ensureVisible(
            lineCtx,
            alignment: 0.35,
            duration: const Duration(milliseconds: 420),
            curve: Curves.easeOutCubic,
          );
        }
      });
    }
  }

  @override
  void initState() {
    super.initState();
    lyricsRevision.addListener(_onLyricsRevision);
    _bindTrack();
    _posSub = audio.player.positionStream.listen((pos) {
      _syncActiveCue(pos: pos);
    });
    _durSub = audio.player.durationStream.listen((dur) {
      if (!mounted || dur == null) return;
      final sec = dur.inMilliseconds / 1000.0;
      if (sec > 10.0 && audio.current != null && lyricsTrackKey(audio.current!) == _trackKey) {
        realignCachedLyricsWithDuration(widget.track, sec);
      }
    });
  }

  @override
  void didUpdateWidget(covariant _Lyrics oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (lyricsTrackKey(oldWidget.track) != lyricsTrackKey(widget.track)) {
      _lineKeys.clear();
      _lastCur = -1;
      _activeCur = -1;
      _bindTrack();
    }
  }

  @override
  void dispose() {
    _posSub?.cancel();
    _durSub?.cancel();
    lyricsRevision.removeListener(_onLyricsRevision);
    _clearCornerSlot();
    super.dispose();
  }

  WidgetBuilder? _publishedCornerBuilder;

  void _clearCornerSlot() {
    final slot = widget.cornerSlot;
    if (slot != null && identical(slot.value, _publishedCornerBuilder)) {
      final target = _publishedCornerBuilder;
      _publishedCornerBuilder = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (identical(slot.value, target)) slot.value = null;
      });
    } else {
      _publishedCornerBuilder = null;
    }
  }

  void _syncCornerSlot(LyricsData? l, String src) {
    final slot = widget.cornerSlot;
    if (slot == null) return;
    if (l == null || l.isEmpty || l.instrumental) {
      _clearCornerSlot();
      return;
    }
    final hasSynced = l.synced.isNotEmpty;
    final hasOffset = hasSynced && _offsetSec.abs() >= 0.05;
    final hasTempo = hasSynced && (_tempo - 1.0).abs() >= 1e-3;
    final offLabel = hasOffset ? _formatOffsetChip(_offsetSec) : null;
    final tempoLabel = hasTempo ? formatLyricsTempo(_tempo) : null;
    final refreshing = _refreshing;
    Widget builder(BuildContext ctx) => _MobileLyricsCornerControl(
          refreshing: refreshing,
          offsetLabel: offLabel,
          onResetOffset: hasOffset ? () => unawaited(_resetOffset()) : null,
          tempoLabel: tempoLabel,
          onResetTempo: hasTempo ? () => unawaited(_resetTempo()) : null,
          onOpenMenu: (btnCtx) => _openLyricsMenu(btnCtx, l, src),
        );
    _publishedCornerBuilder = builder;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (identical(_publishedCornerBuilder, builder)) {
        slot.value = builder;
      }
    });
  }

  void _bindTrack() {
    final key = lyricsTrackKey(widget.track);
    _trackKey = key;
    _alt = peekLyricsAlt(widget.track);
    _offsetSec = peekLyricsOffset(key);
    _tempo = peekLyricsTempo(key);
    final cached = peekCachedLyrics(widget.track);
    if (cached != null) {
      _data = cached.$1;
      _sourceLabel = cached.$2;
      _loading = false;
      _hasError = false;
      final liveDur = audio.player.duration;
      if (liveDur != null && liveDur.inSeconds > 10 && audio.current != null && lyricsTrackKey(audio.current!) == key) {
        final realigned = realignCachedLyricsWithDuration(
          widget.track,
          liveDur.inMilliseconds / 1000.0,
          notify: false,
        );
        final updated = peekCachedLyrics(widget.track);
        if (updated != null) _data = updated.$1;
        if (realigned) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            lyricsRevision.value++;
          });
        }
      }
    } else {
      _data = null;
      _sourceLabel = null;
      _loading = true;
      _hasError = false;
      _loadInitial(key);
    }
    _syncActiveCue(allowScroll: false, triggerSetState: false);
    _hydrateSyncPrefs(key);
  }

  Future<void> _hydrateSyncPrefs(String key) async {
    final savedOff = await getLyricsOffset(key);
    final savedTempo = await getLyricsTempo(key);
    if (!mounted || _trackKey != key) return;
    if ((savedOff - _offsetSec).abs() > 1e-6 || (savedTempo - _tempo).abs() > 1e-6) {
      setState(() {
        _offsetSec = savedOff;
        _tempo = savedTempo;
        _syncActiveCue(allowScroll: false, triggerSetState: false);
      });
    }
  }

  Future<void> _loadInitial(String key) async {
    try {
      final res = await fetchLyricsWithFallback(widget.track);
      if (!mounted || _trackKey != key) return;
      final liveDur = audio.player.duration;
      if (liveDur != null && liveDur.inSeconds > 10 && audio.current != null && lyricsTrackKey(audio.current!) == key) {
        realignCachedLyricsWithDuration(widget.track, liveDur.inMilliseconds / 1000.0);
      }
      final latest = peekCachedLyrics(widget.track) ?? res;
      setState(() {
        _data = latest?.$1;
        _sourceLabel = latest?.$2;
        _alt = peekLyricsAlt(widget.track);
        _loading = false;
        _hasError = false;
        _syncActiveCue(allowScroll: false, triggerSetState: false);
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
    if (cached != null && (cached.$1 != _data || cached.$2 != _sourceLabel)) {
      _applyNewLyricsData(cached.$1, cached.$2, nextAlt);
      setState(() {});
      return;
    }
    if (nextAlt != _alt) {
      _alt = nextAlt;
      changed = true;
    }
    if (changed) {
      _syncActiveCue(allowScroll: false, triggerSetState: false);
      setState(() {});
    }
  }

  Future<void> _adjustOffset(double delta) async {
    tick();
    final next = (_offsetSec + delta).clamp(-10.0, 10.0);
    final snapped = (next * 2.0).round() / 2.0;
    if ((snapped - _offsetSec).abs() < 1e-6) return;
    setState(() {
      _offsetSec = snapped;
      _syncActiveCue(allowScroll: false, triggerSetState: false);
    });
    await setLyricsOffset(_trackKey, snapped);
  }

  Future<void> _resetOffset() async {
    if (_offsetSec.abs() < 1e-6) return;
    tick();
    setState(() {
      _offsetSec = 0.0;
      _syncActiveCue(allowScroll: false, triggerSetState: false);
    });
    await setLyricsOffset(_trackKey, 0.0);
  }

  Future<void> _adjustTempo(double delta) async {
    tick();
    final snapped = snapLyricsTempo(_tempo + delta);
    if ((snapped - _tempo).abs() < 1e-6) return;
    setState(() {
      _tempo = snapped;
      _syncActiveCue(allowScroll: false, triggerSetState: false);
    });
    await setLyricsTempo(_trackKey, snapped);
  }

  Future<void> _resetTempo() async {
    if ((_tempo - 1.0).abs() < 1e-6) return;
    tick();
    setState(() {
      _tempo = 1.0;
      _syncActiveCue(allowScroll: false, triggerSetState: false);
    });
    await setLyricsTempo(_trackKey, 1.0);
  }

  Future<void> _cycleLyrics({bool retryCurrentSlot = false}) async {
    if (_refreshing) return;
    tick();
    final key = _trackKey;
    final prevData = _data;
    final prevLabel = _sourceLabel;
    final isRetry = retryCurrentSlot || _data == null;
    final liveDur = audio.player.duration;
    final liveDurSec = (liveDur != null &&
            liveDur.inSeconds > 10 &&
            audio.current != null &&
            lyricsTrackKey(audio.current!) == key)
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
        final contentChanged = latest.$1 != _data || latest.$2 != _sourceLabel;
        final switchedFromPrev =
            prevData == null || latest.$1 != prevData || latest.$2 != prevLabel;
        setState(() {
          if (contentChanged) {
            _applyNewLyricsData(latest.$1, latest.$2, nextAlt);
          } else {
            _alt = nextAlt;
            _loading = false;
          }
          _refreshing = false;
        });
        if (!isRetry && !switchedFromPrev) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              duration: const Duration(seconds: 2),
              content: Text(tr('Других вариантов текста не нашлось')),
            ),
          );
        }
      } else {
        setState(() {
          _alt = nextAlt;
          _loading = false;
          _refreshing = false;
        });
        if (!isRetry) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              duration: const Duration(seconds: 2),
              content: Text(tr('Других вариантов текста не нашлось')),
            ),
          );
        }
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

  String _formatOffsetChip(double off) {
    final sign = off > 0 ? '+' : '−';
    final numStr = decimal(off.abs(), 1);
    return tr('{v} с').replaceAll('{v}', '$sign$numStr');
  }

  Widget _miniActionChip({
    required ColorScheme cs,
    required String label,
    required String tooltip,
    required VoidCallback? onTap,
    bool active = false,
    IconData? icon,
    bool spinning = false,
  }) {
    final bg = active
        ? cs.secondaryContainer
        : cs.surfaceContainerHighest.withValues(alpha: 0.65);
    final fg = active
        ? cs.onSecondaryContainer
        : (onTap == null ? cs.onSurfaceVariant.withValues(alpha: 0.38) : cs.onSurfaceVariant);
    return Tooltip(
      message: tooltip,
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(999),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: BorderRadius.circular(999),
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 30, minWidth: 34),
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: label.isEmpty ? 8 : 10,
                vertical: 5,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (spinning)
                    SizedBox.square(
                      dimension: 13,
                      child: PolyLiquidLoader(strokeWidth: 1.8, color: fg),
                    )
                  else if (icon != null)
                    Icon(icon, size: 15, color: fg),
                  if ((spinning || icon != null) && label.isNotEmpty)
                    const SizedBox(width: 5),
                  if (label.isNotEmpty)
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: active ? FontWeight.w800 : FontWeight.w700,
                        color: fg,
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

  Future<void> _openLyricsMenu(
    BuildContext btnCtx,
    LyricsData? l,
    String badge,
  ) async {
    tick();
    final overlayObj = Overlay.of(btnCtx).context.findRenderObject();
    final boxObj = btnCtx.findRenderObject();
    if (overlayObj is! RenderBox || boxObj is! RenderBox) return;
    final rect = boxObj.localToGlobal(Offset.zero, ancestor: overlayObj) & boxObj.size;
    final position = RelativeRect.fromRect(rect, Offset.zero & overlayObj.size);

    final cs = Theme.of(btnCtx).colorScheme;
    final hasSynced = l != null && l.synced.isNotEmpty;
    final hasOffset = hasSynced && _offsetSec.abs() >= 0.05;
    final hasTempo = hasSynced && (_tempo - 1.0).abs() >= 1e-3;

    final items = <PopupMenuEntry<_MobileLyricsMenuAction>>[
      PopupMenuItem<_MobileLyricsMenuAction>(
        enabled: false,
        height: 36,
        child: Row(
          children: [
            Icon(Icons.lyrics_outlined, size: 16, color: cs.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                badge,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w800,
                  color: cs.onSurface,
                ),
              ),
            ),
            if (l != null && l.speedScaled) ...[
              const SizedBox(width: 8),
              Icon(Icons.speed_rounded, size: 14, color: cs.tertiary),
            ],
          ],
        ),
      ),
      const PopupMenuDivider(height: 8),
      if (hasSynced) ...[
        PopupMenuItem<_MobileLyricsMenuAction>(
          value: _MobileLyricsMenuAction.earlier,
          enabled: _offsetSec > -10.0,
          height: 42,
          child: Row(
            children: [
              Icon(
                Icons.fast_rewind_rounded,
                size: 18,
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
        PopupMenuItem<_MobileLyricsMenuAction>(
          value: _MobileLyricsMenuAction.later,
          enabled: _offsetSec < 10.0,
          height: 42,
          child: Row(
            children: [
              Icon(
                Icons.fast_forward_rounded,
                size: 18,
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
          PopupMenuItem<_MobileLyricsMenuAction>(
            value: _MobileLyricsMenuAction.reset,
            height: 42,
            child: Row(
              children: [
                Icon(Icons.restart_alt_rounded, size: 18, color: cs.primary),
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
        PopupMenuItem<_MobileLyricsMenuAction>(
          value: _MobileLyricsMenuAction.tempoSlower,
          enabled: _tempo > kMinLyricsTempo + 1e-6,
          height: 42,
          child: Row(
            children: [
              Icon(
                Icons.slow_motion_video_rounded,
                size: 18,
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
        PopupMenuItem<_MobileLyricsMenuAction>(
          value: _MobileLyricsMenuAction.tempoFaster,
          enabled: _tempo < kMaxLyricsTempo - 1e-6,
          height: 42,
          child: Row(
            children: [
              Icon(
                Icons.speed_rounded,
                size: 18,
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
        if (hasTempo)
          PopupMenuItem<_MobileLyricsMenuAction>(
            value: _MobileLyricsMenuAction.tempoReset,
            height: 42,
            child: Row(
              children: [
                Icon(Icons.restart_alt_rounded, size: 18, color: cs.primary),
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
      PopupMenuItem<_MobileLyricsMenuAction>(
        value: _MobileLyricsMenuAction.cycle,
        enabled: !_refreshing,
        height: 42,
        child: Row(
          children: [
            Icon(
              Icons.refresh_rounded,
              size: 18,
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

    final isFlow = isFlowSurfacePreset();
    final isDarkMenu = Theme.of(btnCtx).brightness == Brightness.dark;
    final menuInk = isDarkMenu ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final selected = await showMenu<_MobileLyricsMenuAction>(
      context: btnCtx,
      position: position,
      color: isFlow
          ? (isDarkMenu ? const Color(0xFF000000) : const Color(0xFFF4F3EE))
          : Color.alphaBlend(
              cs.surfaceContainerHighest.withValues(alpha: 0.96),
              cs.surface,
            ),
      surfaceTintColor: Colors.transparent,
      elevation: isFlow ? 4 : 8,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(
          color: isFlow
              ? menuInk.withValues(alpha: isDarkMenu ? 0.16 : 0.14)
              : cs.outlineVariant.withValues(alpha: 0.25),
        ),
      ),
      items: items,
    );
    if (!mounted || selected == null) return;
    switch (selected) {
      case _MobileLyricsMenuAction.earlier:
        unawaited(_adjustOffset(-0.5));
      case _MobileLyricsMenuAction.later:
        unawaited(_adjustOffset(0.5));
      case _MobileLyricsMenuAction.reset:
        unawaited(_resetOffset());
      case _MobileLyricsMenuAction.tempoSlower:
        unawaited(_adjustTempo(-kLyricsTempoStep));
      case _MobileLyricsMenuAction.tempoFaster:
        unawaited(_adjustTempo(kLyricsTempoStep));
      case _MobileLyricsMenuAction.tempoReset:
        unawaited(_resetTempo());
      case _MobileLyricsMenuAction.cycle:
        unawaited(_cycleLyrics());
    }
  }

  Widget _buildInlineFallbackCorner(LyricsData l, String src) {
    final hasSynced = l.synced.isNotEmpty;
    final hasOffset = hasSynced && _offsetSec.abs() >= 0.05;
    final hasTempo = hasSynced && (_tempo - 1.0).abs() >= 1e-3;
    return Align(
      alignment: Alignment.centerRight,
      child: Padding(
        padding: const EdgeInsets.only(top: 10),
        child: _MobileLyricsCornerControl(
          refreshing: _refreshing,
          offsetLabel: hasOffset ? _formatOffsetChip(_offsetSec) : null,
          onResetOffset: hasOffset ? () => unawaited(_resetOffset()) : null,
          tempoLabel: hasTempo ? formatLyricsTempo(_tempo) : null,
          onResetTempo: hasTempo ? () => unawaited(_resetTempo()) : null,
          onOpenMenu: (btnCtx) => _openLyricsMenu(btnCtx, l, src),
        ),
      ),
    );
  }

  Widget _buildEmptyOrError(BuildContext context, String message) {
    final cs = Theme.of(context).colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        _Note(message),
        ClampedTextScale.chrome(
          child: Center(
            child: _miniActionChip(
              cs: cs,
              label: tr('Обновить текст'),
              tooltip: tr('Обновить текст'),
              icon: Icons.refresh_rounded,
              spinning: _refreshing,
              onTap: _refreshing ? null : () => _cycleLyrics(retryCurrentSlot: true),
            ),
          ),
        ),
        const SizedBox(height: 8),
      ],
    );
  }

  Widget _buildSyncedCueText(
    ThemeData t,
    String rawText, {
    required int index,
    required bool active,
    required bool passed,
    required double? syncFontSize,
  }) {
    final cs = t.colorScheme;
    final mainColor = active
        ? cs.onSurface
        : cs.onSurface.withValues(alpha: passed ? .28 : .45);
    final trimmed = rawText.trim();
    if (trimmed.isEmpty) {
      return Text(
        '♪',
        style: t.textTheme.titleLarge!.copyWith(
          fontSize: syncFontSize,
          fontWeight: FontWeight.w800,
          color: mainColor,
        ),
      );
    }

    Widget highlight(String text, {required TextStyle style}) {
      final child = Text(text, style: style);
      if (!active) return child;
      return KaraokeText(
        player: audio.player,
        lines: _data!.synced,
        index: index,
        offsetSec: _offsetSec,
        tempo: _tempo,
        child: child,
      );
    }

    final subLines = trimmed
        .split('\n')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (subLines.length <= 1) {
      return highlight(
        subLines.first,
        style: t.textTheme.titleLarge!.copyWith(
          fontSize: syncFontSize,
          fontWeight: FontWeight.w800,
          height: 1.28,
          color: mainColor,
        ),
      );
    }

    final subFontSize = (syncFontSize ?? (t.textTheme.titleLarge?.fontSize ?? 22.0)) * 0.82;
    final subColor = active
        ? cs.onSurfaceVariant.withValues(alpha: 0.90)
        : cs.onSurface.withValues(alpha: passed ? .24 : .38);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        highlight(
          subLines.first,
          style: t.textTheme.titleLarge!.copyWith(
            fontSize: syncFontSize,
            fontWeight: FontWeight.w800,
            height: 1.26,
            color: mainColor,
          ),
        ),
        for (final sub in subLines.skip(1))
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: highlight(
              sub,
              style: t.textTheme.titleMedium!.copyWith(
                fontSize: subFontSize,
                fontWeight: FontWeight.w700,
                height: 1.28,
                color: subColor,
              ),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context);
    final layout = ScreenLayout.of(context);
    if (_loading) {
      _clearCornerSlot();
      return const _Loading();
    }
    if (_hasError && _data == null) {
      _clearCornerSlot();
      return _buildEmptyOrError(
        context,
        tr('Сервис текстов сейчас недоступен — попробуй позже'),
      );
    }
    final l = _data;
    if (l == null || l.isEmpty) {
      _clearCornerSlot();
      return _buildEmptyOrError(
        context,
        tr('Текст для этой песни не нашёлся'),
      );
    }
    if (l.instrumental) {
      _clearCornerSlot();
      return _Note(tr('Инструментал — без слов'));
    }

    final src = formatLyricsProvider(l.provider) ?? _sourceLabel ?? 'LRCLIB';
    _syncCornerSlot(l, src);
    final inlineCorner = widget.cornerSlot == null;

    if (l.synced.isEmpty) {
      return Column(
        key: ValueKey('plain|$_trackKey|$_renderEpoch'),
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(l.plain, style: t.textTheme.titleMedium?.copyWith(height: 1.6, fontWeight: FontWeight.w600)),
          if (inlineCorner) _buildInlineFallbackCorner(l, src) else const SizedBox(height: 52),
        ],
      );
    }

    // Synced: rebuild only when the active cue index changes (via `_posSub`),
    // avoiding 5 Hz full-tree rebuilds across 50–150 animated lyric rows.
    final syncFontSize = layout.isUltraCompact ? 18.0 : null;
    final cur = _activeCur;
    final curTime =
        (cur >= 0 && cur < l.synced.length) ? l.synced[cur].timeSec : double.negativeInfinity;
    return Listener(
      key: ValueKey('synced|$_trackKey|$_renderEpoch'),
      behavior: HitTestBehavior.translucent,
      onPointerMove: (e) {
        if (e.delta.dy.abs() > 1.5) _userScrolledAt = DateTime.now();
      },
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        for (var i = 0; i < l.synced.length; i++)
          Builder(
            builder: (context) {
              final active = cur >= 0 &&
                  (i == cur || (l.synced[i].timeSec - curTime).abs() <= 0.04);
              final passed = cur >= 0 && !active && i < cur;
              return InkWell(
                key: _keyFor(i),
                borderRadius: BorderRadius.circular(12),
                onTap: () {
                  tick();
                  final seekSec = lyricSeekTargetSec(
                    l.synced[i].timeSec,
                    offsetSec: _offsetSec,
                    tempo: _tempo,
                  );
                  audio.seek(Duration(milliseconds: (seekSec * 1000).round()));
                },
                child: AnimatedPadding(
                  duration: const Duration(milliseconds: 280),
                  curve: Curves.easeOutCubic,
                  padding: EdgeInsets.fromLTRB(active ? 8 : 4, 6, 8, 6),
                  child: AnimatedScale(
                    scale: active ? 1.03 : 0.98,
                    alignment: Alignment.centerLeft,
                    duration: const Duration(milliseconds: 280),
                    curve: Curves.easeOutCubic,
                    child: _buildSyncedCueText(
                      t,
                      l.synced[i].text,
                      index: i,
                      active: active,
                      passed: passed,
                      syncFontSize: syncFontSize,
                    ),
                  ),
                ),
              );
            },
          ),
        if (inlineCorner) _buildInlineFallbackCorner(l, src) else const SizedBox(height: 52),
      ]),
    );
  }
}

class _MobileLyricsCornerControl extends StatefulWidget {
  const _MobileLyricsCornerControl({
    required this.refreshing,
    required this.onOpenMenu,
    this.offsetLabel,
    this.onResetOffset,
    this.tempoLabel,
    this.onResetTempo,
  });

  final bool refreshing;
  final String? offsetLabel;
  final VoidCallback? onResetOffset;
  final String? tempoLabel;
  final VoidCallback? onResetTempo;
  final Future<void> Function(BuildContext btnCtx) onOpenMenu;

  @override
  State<_MobileLyricsCornerControl> createState() => _MobileLyricsCornerControlState();
}

class _MobileLyricsCornerControlState extends State<_MobileLyricsCornerControl> {
  bool _menuOpen = false;

  Future<void> _handleOpen(BuildContext btnCtx) async {
    if (_menuOpen) return;
    setState(() => _menuOpen = true);
    try {
      await widget.onOpenMenu(btnCtx);
    } finally {
      if (mounted) setState(() => _menuOpen = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isFlow = isFlowSurfacePreset();
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final active = _menuOpen || widget.refreshing;
    final hasCustomSync = widget.offsetLabel != null || widget.tempoLabel != null;
    final fg = isFlow
        ? (active || hasCustomSync ? ink : ink.withValues(alpha: 0.72))
        : (active ? cs.onSurface : cs.onSurfaceVariant);

    return ClampedTextScale.chrome(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!isFlow && widget.offsetLabel != null) ...[
            Tooltip(
              message: tr('Сбросить сдвиг'),
              child: Material(
                color: cs.primary.withValues(alpha: active ? 0.26 : 0.18),
                borderRadius: BorderRadius.circular(999),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: widget.onResetOffset,
                  borderRadius: BorderRadius.circular(999),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                    child: Text(
                      widget.offsetLabel!,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: cs.primary,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 6),
          ],
          if (!isFlow && widget.tempoLabel != null) ...[
            Tooltip(
              message: tr('Сбросить темп текста'),
              child: Material(
                color: cs.tertiary.withValues(alpha: active ? 0.26 : 0.18),
                borderRadius: BorderRadius.circular(999),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: widget.onResetTempo,
                  borderRadius: BorderRadius.circular(999),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
                    child: Text(
                      widget.tempoLabel!,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        color: cs.tertiary,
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
                opacity: active || (isFlow && hasCustomSync) ? 0.96 : 0.72,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 160),
                  curve: Curves.easeOutCubic,
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: isFlow
                        ? (isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE))
                            .withValues(alpha: 0.90)
                        : cs.surfaceContainerHighest.withValues(alpha: active ? 0.92 : 0.62),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: isFlow
                          ? ink.withValues(alpha: active || hasCustomSync ? 0.30 : 0.15)
                          : cs.outlineVariant.withValues(alpha: active ? 0.35 : 0.20),
                    ),
                  ),
                  child: Material(
                    color: Colors.transparent,
                    shape: const CircleBorder(),
                    clipBehavior: Clip.antiAlias,
                    child: InkWell(
                      key: const ValueKey('mobile_lyrics_options_btn'),
                      customBorder: const CircleBorder(),
                      onTap: () => unawaited(_handleOpen(btnCtx)),
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          if (widget.refreshing)
                            SizedBox.square(
                              dimension: 14,
                              child: PolyLiquidLoader(
                                strokeWidth: 1.8,
                                color: fg,
                              ),
                            )
                          else
                            Icon(
                              Icons.more_horiz_rounded,
                              size: 18,
                              color: fg,
                            ),
                          if (isFlow && hasCustomSync && !widget.refreshing)
                            Positioned(
                              top: 6,
                              right: 6,
                              child: Container(
                                width: 5,
                                height: 5,
                                decoration: BoxDecoration(
                                  color: ink,
                                  shape: BoxShape.circle,
                                ),
                              ),
                            ),
                        ],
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

class _Loading extends StatelessWidget {
  const _Loading();
  @override
  Widget build(BuildContext context) => const Padding(padding: EdgeInsets.all(28), child: Center(child: PolyLiquidLoader()));
}

class _Note extends StatelessWidget {
  const _Note(this.text);
  final String text;
  @override
  Widget build(BuildContext context) =>
      Padding(padding: const EdgeInsets.all(24), child: Text(text, textAlign: TextAlign.center, style: TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant)));
}

/// The concept's switch: one rounded track, the active item a filled pill inside it.
/// [dense]: a small centred chip-sized version (source pickers).
class PillSwitch extends StatelessWidget {
  const PillSwitch({super.key, required this.items, required this.selected, required this.onChanged, this.dense = false});
  final List<(IconData?, String)> items;
  final int selected;
  final ValueChanged<int> onChanged;
  final bool dense;
  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final layout = ScreenLayout.of(context);
    final h = dense ? 32.0 : (layout.isSplitOrShort ? 38.0 : 44.0);

    return ClampedTextScale.chrome(
      child: LayoutBuilder(
        builder: (context, c) {
          final count = math.max(1, items.length);
          final perItem = c.maxWidth.isFinite ? (c.maxWidth - 8.0) / count : 120.0;
          final tight = !dense && perItem < 102.0;
          final veryTight = !dense && perItem < 78.0;

          final flow = isFlowSurfacePreset();
          final isDark = Theme.of(context).brightness == Brightness.dark;
          final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
          final ctaFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);
          final lava = isLavaGlassPreset();

          Widget item(int i) {
            final on = selected == i;
            final fg = flow
                ? (on ? ctaFg : ink.withValues(alpha: isDark ? 0.58 : 0.62))
                : (lava
                    ? (on ? LavaGlassPalette.satinWhite : Colors.white.withValues(alpha: 0.56))
                    : (on ? cs.onPrimary : cs.onSurfaceVariant));
            final showIcon = items[i].$1 != null && !veryTight;
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => onChanged(i),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                height: h,
                padding: EdgeInsets.symmetric(horizontal: dense ? (layout.isUltraCompact ? 10 : 14) : (tight ? 4 : 8)),
                decoration: BoxDecoration(
                  color: on
                      ? (flow ? ink : (lava ? Colors.white.withValues(alpha: 0.13) : cs.primary))
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(h / 2),
                ),
                child: Row(mainAxisSize: MainAxisSize.min, mainAxisAlignment: MainAxisAlignment.center, children: [
                  if (showIcon) ...[
                    Icon(items[i].$1, size: dense ? 15 : (tight ? 15 : 18), color: fg),
                    SizedBox(width: tight ? 4 : 6),
                  ],
                  Flexible(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        items[i].$2,
                        maxLines: 1,
                        style: TextStyle(
                          fontWeight: FontWeight.w700,
                          fontSize: dense ? 13 : (tight ? 12.5 : 14),
                          color: fg,
                        ),
                      ),
                    ),
                  ),
                ]),
              ),
            );
          }

          final track = Container(
            padding: EdgeInsets.all(dense ? 3 : 4),
            decoration: BoxDecoration(
              color: flow
                  ? ink.withValues(alpha: isDark ? 0.045 : 0.04)
                  : (lava
                      ? Colors.white.withValues(alpha: 0.055)
                      : cs.surfaceContainerHigh),
              borderRadius: BorderRadius.circular(h / 2 + 4),
              border: flow
                  ? Border.all(
                      color: ink.withValues(alpha: isDark ? 0.11 : 0.12),
                      width: 1.0,
                    )
                  : (lava
                      ? Border.all(
                          color: Colors.white.withValues(alpha: 0.075),
                          width: 0.85,
                        )
                      : null),
            ),
            child: Row(mainAxisSize: dense ? MainAxisSize.min : MainAxisSize.max, children: [
              for (var i = 0; i < items.length; i++) dense ? Flexible(child: item(i)) : Expanded(child: item(i)),
            ]),
          );
          return dense ? Center(child: track) : track;
        },
      ),
    );
  }
}

/// The scrubber with the crowd's hottest 30 s marked on it (a soft band on the line,
/// ⚡ above its start — tap it to jump there). No snippet: the plain scrubber.
class SnippetScrubber extends StatefulWidget {
  const SnippetScrubber({super.key, required this.track});
  final Track? track;
  @override
  State<SnippetScrubber> createState() => _SnippetScrubberState();
}

class _SnippetScrubberState extends State<SnippetScrubber> {
  late final Future<Snippet?>? snip = widget.track == null
      ? null
      : snippet(source: widget.track!.source, id: widget.track!.id, durationSec: widget.track!.durationSec);
  @override
  Widget build(BuildContext context) => FutureBuilder<Snippet?>(
        future: snip,
        builder: (context, s) {
          final sn = s.data;
          final dur = widget.track?.durationSec ?? 0;
          if (sn == null || dur <= 0) return const WavyScrubber();
          final startSec = sn.startSec.round();
          return WavyScrubber(
            hot: ((sn.startSec / dur).clamp(0.0, 1.0), (sn.endSec / dur).clamp(0.0, 1.0)),
            hotLabel: '${startSec ~/ 60}:${(startSec % 60).toString().padLeft(2, '0')}',
            onHot: () => audio.seek(Duration(milliseconds: (sn.startSec * 1000).round())),
          );
        },
      );
}

/// Presets: gains (dB) at 60 Hz, 150, 400, 1k, 2.4k, 6k, 15k — the same curves as on the site.
const eqPresets = <String, List<double>>{
  'Без эффектов': [0, 0, 0, 0, 0, 0, 0],
  'Бас': [6, 5, 3, 0, -2, -3, -4],
  'Вокал': [-2, 0, 3, 5, 4, 1, -1],
  'Высокие': [-3, -2, 0, 2, 4, 6, 7],
  'Рок': [5, 3, -1, -2, 1, 4, 5],
  'Электроника': [4, 2, -2, -3, 2, 3, 4],
};

/// The Android equalizer sheet with universal + per-track presets, response curve,
/// plus Flow Surface Sleep Timer & Playback Speed/Quality quick controls.
/// Opens immediately even before the first track starts playing.
Future<void> equalizerSheet(BuildContext context) async {
  if (DesktopNavScope.peek(context) != null) {
    return showDesktopEqualizerDialog(context);
  }
  final eq = audio.equalizer;
  final params = await audio.peekEqualizerParameters();
  if (!context.mounted) return;
  final isFlow = isFlowSurfacePreset();
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
  final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
  await showModalBottomSheet(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    backgroundColor: isFlow ? flowBg : null,
    shape: isFlow
        ? RoundedRectangleBorder(
            borderRadius: const BorderRadius.vertical(top: Radius.circular(24)),
            side: BorderSide(
              color: flowInk.withValues(alpha: isDark ? 0.14 : 0.12),
              width: 1,
            ),
          )
        : null,
    constraints: const BoxConstraints(maxWidth: 560),
    builder: (ctx) {
      final layout = ScreenLayout.of(ctx);
      final hPad = isFlow ? 0.0 : layout.horizontalPadding;
      return SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: layout.height * 0.92),
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(hPad, 0, hPad, isFlow ? 12 : 18),
            child: ClampedTextScale.chrome(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  PolyEqualizerPanel(
                    handler: audio,
                    eq: eq,
                    params: params,
                    compact: true,
                    onClose: () => Navigator.of(ctx).pop(),
                  ),
                  if (isFlow) const FlowAudioExtrasStrip(),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}

/// Compact Flow Surface Sleep Timer pills + Playback Speed / Audio Quality pills
/// rendered at the bottom of the mobile audio/EQ sheet (zero muddy grey boxes).
class FlowAudioExtrasStrip extends StatefulWidget {
  const FlowAudioExtrasStrip({super.key});

  @override
  State<FlowAudioExtrasStrip> createState() => _FlowAudioExtrasStripState();
}

class _FlowAudioExtrasStripState extends State<FlowAudioExtrasStrip> {
  String _streamKbps = '0';

  @override
  void initState() {
    super.initState();
    unawaited(_loadQuality());
  }

  Future<void> _loadQuality() async {
    try {
      final v = await getSetting(key: 'stream_kbps');
      if (mounted && v != null && v.isNotEmpty) {
        setState(() => _streamKbps = v);
      }
    } catch (_) {}
  }

  String _qualityLabel() => switch (_streamKbps) {
        '160' || '128' => tr('Обычное · 160'),
        '64' => tr('Экономия · 64'),
        _ => tr('Высокое · Макс'),
      };

  Future<void> _cycleQuality() async {
    tick();
    final next = switch (_streamKbps) {
      '0' => '160',
      '160' || '128' => '64',
      _ => '0',
    };
    setState(() => _streamKbps = next);
    try {
      await setSetting(key: 'stream_kbps', value: next);
      await setStreamQuality(maxKbps: int.parse(next));
    } catch (_) {}
  }

  Future<void> _cycleSpeed() async {
    tick();
    const steps = <double>[0.75, 1.0, 1.25, 1.5, 2.0];
    final cur = audio.player.speed;
    var nextIdx = 1;
    for (var i = 0; i < steps.length; i++) {
      if ((cur - steps[i]).abs() < 0.08) {
        nextIdx = (i + 1) % steps.length;
        break;
      }
    }
    await audio.player.setSpeed(steps[nextIdx]);
    if (mounted) setState(() {});
  }

  String _formatSpeed(double s) {
    if ((s - s.roundToDouble()).abs() < 0.01) return '${s.toStringAsFixed(1)}×';
    return '${s.toStringAsFixed(2).replaceFirst(RegExp(r'0$'), '')}×';
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.60);
    final ink3 = ink.withValues(alpha: isDark ? 0.36 : 0.44);
    final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.10);
    final subtle = ink.withValues(alpha: isDark ? 0.032 : 0.028);
    final ctaFg = isDark ? const Color(0xFF050506) : const Color(0xFFFFFFFF);

    final at = audio.sleepAt;
    final afterTracks = audio.sleepAfterTracks;
    final leftMin = at != null
        ? (at.difference(DateTime.now()).inMinutes + 1).clamp(1, 999)
        : 0;
    final activeText = afterTracks == 1
        ? tr('Активен · до конца трека')
        : (at != null
            ? '${tr('Активен')} · $leftMin ${tr('мин')}'
            : tr('Выключен'));

    Widget sleepPill({
      required String label,
      required bool active,
      required VoidCallback onTap,
    }) {
      return Material(
        color: active ? ink : subtle,
        shape: StadiumBorder(
          side: BorderSide(
            color: active ? ink : hairline,
            width: 1,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: active ? ctaFg : ink2,
              ),
            ),
          ),
        ),
      );
    }

    final speed = audio.player.speed;

    return Padding(
      padding: const EdgeInsets.fromLTRB(18, 0, 18, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Divider(height: 1, thickness: 1, color: hairline),
          const SizedBox(height: 14),
          Row(
            children: [
              PolyMinimalIcon(PolyIconKind.moon, size: 16, color: ink),
              const SizedBox(width: 7),
              Text(
                tr('Таймер сна'),
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: ink,
                ),
              ),
              const Spacer(),
              Text(
                activeText,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: (at != null || afterTracks != null) ? ink : ink3,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 7,
            runSpacing: 7,
            children: [
              for (final (min, label) in <(int, String)>[
                (15, tr('15 мин')),
                (30, tr('30 мин')),
                (45, tr('45 мин')),
                (60, tr('1 час')),
              ])
                sleepPill(
                  label: label,
                  active: at != null && (leftMin - min).abs() <= 2,
                  onTap: () {
                    tick();
                    if (at != null && (leftMin - min).abs() <= 2) {
                      audio.setSleepTimer(null);
                    } else {
                      audio.setSleepTimer(Duration(minutes: min));
                    }
                    setState(() {});
                  },
                ),
              sleepPill(
                label: tr('Конец трека'),
                active: afterTracks == 1,
                onTap: () {
                  tick();
                  audio.setSleepAfterTracks(afterTracks == 1 ? null : 1);
                  setState(() {});
                },
              ),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: Material(
                  color: subtle,
                  borderRadius: BorderRadius.circular(10),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: _cycleSpeed,
                    child: Container(
                      height: 36,
                      padding: const EdgeInsets.symmetric(horizontal: 11),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: hairline),
                      ),
                      child: Row(
                        children: [
                          Text(
                            tr('Скорость'),
                            style: TextStyle(fontSize: 11.5, color: ink3),
                          ),
                          const Spacer(),
                          Text(
                            _formatSpeed(speed),
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                              color: ink,
                              fontFeatures: const [FontFeature.tabularFigures()],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Material(
                  color: subtle,
                  borderRadius: BorderRadius.circular(10),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: _cycleQuality,
                    child: Container(
                      height: 36,
                      padding: const EdgeInsets.symmetric(horizontal: 11),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: hairline),
                      ),
                      child: Row(
                        children: [
                          Text(
                            tr('Качество'),
                            style: TextStyle(fontSize: 11.5, color: ink3),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              _qualityLabel(),
                              textAlign: TextAlign.right,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11.8,
                                fontWeight: FontWeight.w700,
                                color: ink,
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
        ],
      ),
    );
  }
}
