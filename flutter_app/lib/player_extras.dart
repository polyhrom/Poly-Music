// Player additions: the like button and the «Далее / Текст / Похожие» tabs.
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';

import 'artist_page.dart' show downloadsVersion, isDownloading, downloadTrack, removeTrackDownload;
import 'confirm_dialog.dart';
import 'desktop/desktop_dialogs.dart' show showDesktopEqualizerDialog;
import 'desktop/desktop_theme_tokens.dart' show DesktopNavScope;
import 'i18n.dart';
import 'lyric_hit.dart'
    show
        LyricsData,
        fetchLyricsWithFallback,
        formatLyricsProvider,
        getLyricsOffset,
        lyricsRevision,
        lyricsTrackKey,
        peekCachedLyrics,
        peekLyricsAlt,
        peekLyricsOffset,
        setLyricsOffset;
import 'main.dart' show audio, TrackGroup, WavyScrubber;
import 'responsive.dart';
import 'settings_page.dart' show tick;
import 'smart_wave.dart' show toggleTrackFavoriteWithWave;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart';

/// Bumped on every like/unlike, so lists showing favourites refresh.
final favoritesVersion = ValueNotifier<int>(0);

/// Download / downloading / downloaded (tap again: remove the download).
class DownloadButton extends StatelessWidget {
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
  Widget build(BuildContext context) {
    final layout = ScreenLayout.of(context);
    final dim = size ?? layout.iconTapSize;
    final t = track;
    if (t == null || t.source == 'local') {
      return keepSlot ? SizedBox.square(dimension: dim) : const SizedBox.shrink();
    }
    final btnStyle = layout.compactIconButtonStyle(size: dim);
    final icoSize = (dim * 0.56).clamp(20.0, 24.0);
    return ValueListenableBuilder<int>(
      valueListenable: downloadsVersion,
      builder: (context, v, _) {
        if (isDownloading(t)) {
          return SizedBox.square(
            dimension: dim,
            child: const Center(
              child: SizedBox.square(
                dimension: 20,
                child: CircularProgressIndicator(strokeWidth: 2.5),
              ),
            ),
          );
        }
        return FutureBuilder<bool>(
          key: ValueKey('${t.source}:${t.id}:$v'),
          future: isDownloaded(source: t.source, id: t.id),
          builder: (context, snap) => snap.data == true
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
                  icon: Icon(Icons.download_done_rounded, color: Theme.of(context).colorScheme.primary),
                )
              : IconButton(
                  style: btnStyle,
                  iconSize: icoSize,
                  tooltip: tr('Скачать'),
                  onPressed: () => downloadTrack(context, t),
                  icon: Icon(Icons.download_rounded, color: Theme.of(context).colorScheme.onSurfaceVariant),
                ),
        );
      },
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
    final v = await isFavorite(source: t.source, id: t.id);
    if (mounted && v != liked) setState(() => liked = v);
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
              tick();
              final want = !liked;
              setState(() => liked = want); // at once; the database catches up
              if (want) _pulse.forward(from: 0);
              try {
                final v = await toggleTrackFavoriteWithWave(widget.track!);
                favoritesVersion.value++;
                if (mounted && v != want) setState(() => liked = v);
              } catch (_) {
                if (mounted) setState(() => liked = !want);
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
            color: liked ? s.primary : s.onSurfaceVariant,
          ),
        ),
      ),
    );
  }
}

class PlayerTabs extends StatefulWidget {
  const PlayerTabs({super.key, this.initialTab = 0});
  final int initialTab;
  @override
  State<PlayerTabs> createState() => _PlayerTabsState();
}

class _PlayerTabsState extends State<PlayerTabs> {
  late int tab = widget.initialTab.clamp(0, 2);

  @override
  void didUpdateWidget(covariant PlayerTabs oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialTab != widget.initialTab) {
      tab = widget.initialTab.clamp(0, 2);
    }
  }

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        PillSwitch(
          items: [(Icons.queue_music_rounded, tr('Далее')), (Icons.lyrics_rounded, tr('Текст')), (Icons.radio_rounded, tr('Похожие'))],
          selected: tab,
          onChanged: (i) {
            if (i == tab) return;
            tick();
            setState(() => tab = i);
          },
        ),
        const SizedBox(height: 14),
        StreamBuilder<MediaItem?>(
          stream: audio.mediaItem,
          initialData: audio.mediaItem.value,
          builder: (context, _) {
            final t = audio.current;
            if (t == null) return const SizedBox.shrink();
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
                  1 => _Lyrics(key: ValueKey('l${t.url}'), track: t),
                  _ => _Similar(key: ValueKey('s${t.url}'), track: t),
                },
              ),
            );
          },
        ),
      ]);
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
          if (rest.isEmpty) return _Note(tr('Очередь закончилась'));
          return TrackGroup(tracks: rest, onPlay: (k) => audio.skipToQueueItem(i + 1 + k));
        },
      );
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

class _Lyrics extends StatefulWidget {
  const _Lyrics({super.key, required this.track});
  final Track track;
  @override
  State<_Lyrics> createState() => _LyricsState();
}

class _LyricsState extends State<_Lyrics> {
  final Map<int, GlobalKey> _lineKeys = {};
  int _lastCur = -1;
  DateTime _userScrolledAt = DateTime.fromMillisecondsSinceEpoch(0);

  late String _trackKey;
  LyricsData? _data;
  String? _sourceLabel;
  bool _loading = true;
  bool _refreshing = false;
  bool _hasError = false;
  int _alt = 0;
  double _offsetSec = 0.0;

  GlobalKey _keyFor(int i) => _lineKeys.putIfAbsent(i, () => GlobalKey());

  @override
  void initState() {
    super.initState();
    lyricsRevision.addListener(_onLyricsRevision);
    _bindTrack();
  }

  @override
  void didUpdateWidget(covariant _Lyrics oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (lyricsTrackKey(oldWidget.track) != lyricsTrackKey(widget.track)) {
      _lineKeys.clear();
      _lastCur = -1;
      _bindTrack();
    }
  }

  @override
  void dispose() {
    lyricsRevision.removeListener(_onLyricsRevision);
    super.dispose();
  }

  void _bindTrack() {
    final key = lyricsTrackKey(widget.track);
    _trackKey = key;
    _alt = peekLyricsAlt(widget.track);
    _offsetSec = peekLyricsOffset(key);
    final cached = peekCachedLyrics(widget.track);
    if (cached != null) {
      _data = cached.$1;
      _sourceLabel = cached.$2;
      _loading = false;
      _hasError = false;
    } else {
      _data = null;
      _sourceLabel = null;
      _loading = true;
      _hasError = false;
      _loadInitial(key);
    }
    _hydrateOffset(key);
  }

  Future<void> _hydrateOffset(String key) async {
    final saved = await getLyricsOffset(key);
    if (!mounted || _trackKey != key) return;
    if ((saved - _offsetSec).abs() > 1e-6) {
      setState(() => _offsetSec = saved);
    }
  }

  Future<void> _loadInitial(String key) async {
    try {
      final res = await fetchLyricsWithFallback(widget.track);
      if (!mounted || _trackKey != key) return;
      setState(() {
        _data = res?.$1;
        _sourceLabel = res?.$2;
        _alt = peekLyricsAlt(widget.track);
        _loading = false;
        _hasError = false;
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
    if (cached != null && (cached.$1 != _data || cached.$2 != _sourceLabel)) {
      _data = cached.$1;
      _sourceLabel = cached.$2;
      _loading = false;
      _hasError = false;
      changed = true;
    }
    if (nextAlt != _alt) {
      _alt = nextAlt;
      changed = true;
    }
    if (changed) setState(() {});
  }

  Future<void> _adjustOffset(double delta) async {
    tick();
    final next = (_offsetSec + delta).clamp(-10.0, 10.0);
    final snapped = (next * 2.0).round() / 2.0;
    if ((snapped - _offsetSec).abs() < 1e-6) return;
    setState(() => _offsetSec = snapped);
    await setLyricsOffset(_trackKey, snapped);
  }

  Future<void> _resetOffset() async {
    if (_offsetSec.abs() < 1e-6) return;
    tick();
    setState(() => _offsetSec = 0.0);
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
        _lastCur = -1;
        setState(() {
          _data = res.$1;
          _sourceLabel = res.$2;
          _alt = nextAlt;
          _loading = false;
          _refreshing = false;
        });
      } else {
        setState(() {
          _alt = nextAlt;
          _loading = false;
          _refreshing = false;
        });
        if (_data != null && nextAlt != 0) {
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
                      child: CircularProgressIndicator(strokeWidth: 1.8, color: fg),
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

  Widget _buildHeaderControls(BuildContext context, LyricsData l, String badge) {
    final cs = Theme.of(context).colorScheme;
    final layout = ScreenLayout.of(context);
    final hasSynced = l.synced.isNotEmpty;
    final hasOffset = _offsetSec.abs() >= 0.05;
    final compactRefreshOnly = layout.isUltraCompact && hasSynced;

    return ClampedTextScale.chrome(
      child: Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: cs.primaryContainer.withValues(alpha: 0.72),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.lyrics_outlined, size: 14, color: cs.onPrimaryContainer),
                  const SizedBox(width: 5),
                  Text(
                    badge,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w800,
                      color: cs.onPrimaryContainer,
                    ),
                  ),
                ],
              ),
            ),
            if (l.speedScaled)
              Tooltip(
                message: tr('Подстроено под темп'),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                  decoration: BoxDecoration(
                    color: cs.tertiaryContainer.withValues(alpha: 0.72),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.speed_rounded, size: 13, color: cs.onTertiaryContainer),
                      if (!layout.isFoldCover) ...[
                        const SizedBox(width: 4),
                        Text(
                          tr('Подстроено под темп'),
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: cs.onTertiaryContainer,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            if (hasSynced) ...[
              _miniActionChip(
                cs: cs,
                label: tr('−0,5 с'),
                tooltip: tr('Раньше на 0,5 с'),
                onTap: _offsetSec <= -10.0 ? null : () => _adjustOffset(-0.5),
              ),
              if (hasOffset)
                _miniActionChip(
                  cs: cs,
                  label: _formatOffsetChip(_offsetSec),
                  tooltip: tr('Сбросить сдвиг'),
                  active: true,
                  onTap: _resetOffset,
                ),
              _miniActionChip(
                cs: cs,
                label: tr('+0,5 с'),
                tooltip: tr('Позже на 0,5 с'),
                onTap: _offsetSec >= 10.0 ? null : () => _adjustOffset(0.5),
              ),
            ],
            _miniActionChip(
              cs: cs,
              label: compactRefreshOnly ? '' : tr('Другой текст'),
              tooltip: tr('Другой текст'),
              icon: Icons.refresh_rounded,
              spinning: _refreshing,
              onTap: _refreshing ? null : _cycleLyrics,
            ),
          ],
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

    final subLines = trimmed
        .split('\n')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (subLines.length <= 1) {
      return Text(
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
        Text(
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
            child: Text(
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
    if (_loading) return const _Loading();
    if (_hasError && _data == null) {
      return _buildEmptyOrError(
        context,
        tr('Сервис текстов сейчас недоступен — попробуй позже'),
      );
    }
    final l = _data;
    if (l == null || l.isEmpty) {
      return _buildEmptyOrError(
        context,
        tr('Текст для этой песни не нашёлся'),
      );
    }
    if (l.instrumental) return _Note(tr('Инструментал — без слов'));

    final src = formatLyricsProvider(l.provider) ?? _sourceLabel ?? 'LRCLIB';
    if (l.synced.isEmpty) {
      return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _buildHeaderControls(context, l, src),
        Text(l.plain, style: t.textTheme.titleMedium?.copyWith(height: 1.6, fontWeight: FontWeight.w600)),
        const SizedBox(height: 8),
        Text(tr('Тексты: {s}').replaceAll('{s}', src), style: t.textTheme.labelSmall?.copyWith(color: t.colorScheme.onSurfaceVariant)),
      ]);
    }

    // Synced: the current line is bright, gently scrolled into view; tap a line to jump there.
    final syncFontSize = layout.isUltraCompact ? 18.0 : null;
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerMove: (e) {
        if (e.delta.dy.abs() > 1.5) _userScrolledAt = DateTime.now();
      },
      child: StreamBuilder<Duration>(
        stream: audio.player.positionStream,
        builder: (context, pos) {
          final posSec = (pos.data ?? audio.player.position).inMilliseconds / 1000.0;
          final effectiveSec = posSec + 0.20 - _offsetSec;
          var cur = -1;
          for (var i = 0; i < l.synced.length; i++) {
            if (l.synced[i].timeSec <= effectiveSec) cur = i;
          }
          final curTime = cur >= 0 ? l.synced[cur].timeSec : double.negativeInfinity;
          if (cur != _lastCur) {
            final prev = _lastCur;
            _lastCur = cur;
            if (cur >= 0 && prev >= 0 && DateTime.now().difference(_userScrolledAt) > const Duration(seconds: 3)) {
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
          return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            _buildHeaderControls(context, l, src),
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
                      final seekSec = math.max(0.0, l.synced[i].timeSec + _offsetSec);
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
                          active: active,
                          passed: passed,
                          syncFontSize: syncFontSize,
                        ),
                      ),
                    ),
                  );
                },
              ),
            const SizedBox(height: 8),
            Text(tr('Тексты: {s}').replaceAll('{s}', src), style: t.textTheme.labelSmall?.copyWith(color: t.colorScheme.onSurfaceVariant)),
          ]);
        },
      ),
    );
  }
}

class _Loading extends StatelessWidget {
  const _Loading();
  @override
  Widget build(BuildContext context) => const Padding(padding: EdgeInsets.all(28), child: Center(child: CircularProgressIndicator()));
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

          Widget item(int i) {
            final on = selected == i;
            final fg = on ? cs.onPrimary : cs.onSurfaceVariant;
            final showIcon = items[i].$1 != null && !veryTight;
            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => onChanged(i),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 220),
                curve: Curves.easeOutCubic,
                height: h,
                padding: EdgeInsets.symmetric(horizontal: dense ? (layout.isUltraCompact ? 10 : 14) : (tight ? 4 : 8)),
                decoration: BoxDecoration(color: on ? cs.primary : Colors.transparent, borderRadius: BorderRadius.circular(h / 2)),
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
            decoration: BoxDecoration(color: cs.surfaceContainerHigh, borderRadius: BorderRadius.circular(h / 2 + 4)),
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
const _eqFreqs = [60.0, 150.0, 400.0, 1000.0, 2400.0, 6000.0, 15000.0];
const eqPresets = <String, List<double>>{
  'Без эффектов': [0, 0, 0, 0, 0, 0, 0],
  'Бас': [6, 5, 3, 0, -2, -3, -4],
  'Вокал': [-2, 0, 3, 5, 4, 1, -1],
  'Высокие': [-3, -2, 0, 2, 4, 6, 7],
  'Рок': [5, 3, -1, -2, 1, 4, 5],
  'Электроника': [4, 2, -2, -3, 2, 3, 4],
};

/// A preset's gain at [hz]: interpolated on a log-frequency scale.
double _presetGain(List<double> g, double hz) {
  if (hz <= _eqFreqs.first) return g.first;
  if (hz >= _eqFreqs.last) return g.last;
  for (var i = 0; i < _eqFreqs.length - 1; i++) {
    final a = _eqFreqs[i], b = _eqFreqs[i + 1];
    if (hz <= b) {
      final k = (math.log(hz) - math.log(a)) / (math.log(b) - math.log(a));
      return g[i] + (g[i + 1] - g[i]) * k;
    }
  }
  return 0;
}

/// The Android equalizer's bands as vertical-ish sliders (or desktop dialog).
Future<void> equalizerSheet(BuildContext context) async {
  if (DesktopNavScope.peek(context) != null) {
    return showDesktopEqualizerDialog(context);
  }
  final eq = audio.equalizer;
  await eq.setEnabled(true);
  final params = await eq.parameters;
  if (!context.mounted) return;
  await showModalBottomSheet(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    constraints: const BoxConstraints(maxWidth: 560),
    builder: (ctx) {
      final layout = ScreenLayout.of(ctx);
      final hPad = layout.horizontalPadding;
      final freqW = layout.isUltraCompact ? 54.0 : 64.0;
      final gainW = layout.isUltraCompact ? 40.0 : 48.0;
      final cs = Theme.of(ctx).colorScheme;
      return SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: layout.height * 0.88),
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(hPad, 0, hPad, 16),
            child: ClampedTextScale.chrome(
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Text(tr('Эквалайзер'), style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
                const SizedBox(height: 10),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(children: [
                    for (final p in eqPresets.entries)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: Material(
                          color: cs.secondaryContainer,
                          shape: const StadiumBorder(),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            onTap: () {
                              tick();
                              for (final b in params.bands) {
                                // centerFrequency is in Hz
                                b.setGain(_presetGain(p.value, b.centerFrequency).clamp(params.minDecibels, params.maxDecibels));
                              }
                            },
                            child: Padding(
                              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                              child: Text(
                                tr(p.key),
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                  color: cs.onSecondaryContainer,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ]),
                ),
                const SizedBox(height: 8),
                for (final b in params.bands)
                  StreamBuilder<double>(
                    stream: b.gainStream,
                    builder: (context, g) => Row(children: [
                      SizedBox(
                        width: freqW,
                        child: Text(
                          b.centerFrequency >= 1000
                              ? '${(b.centerFrequency / 1000).round()} ${tr('кГц')}'
                              : '${b.centerFrequency.round()} ${tr('Гц')}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      Expanded(
                        child: Slider(
                          min: params.minDecibels,
                          max: params.maxDecibels,
                          value: (g.data ?? b.gain).clamp(params.minDecibels, params.maxDecibels),
                          onChanged: b.setGain,
                        ),
                      ),
                      SizedBox(
                        width: gainW,
                        child: Text(
                          (g.data ?? b.gain).toStringAsFixed(1),
                          maxLines: 1,
                          textAlign: TextAlign.end,
                        ),
                      ),
                    ]),
                  ),
                TextButton(
                  onPressed: () async {
                    if (!await showPolyConfirmDialog(
                      context,
                      title: tr('Сбросить эквалайзер?'),
                      message: tr('Все полосы эквалайзера вернутся к 0 дБ.'),
                      isDanger: false,
                    )) {
                      return;
                    }
                    tick();
                    for (final b in params.bands) {
                      b.setGain(0);
                    }
                  },
                  child: Text(tr('Сбросить')),
                ),
              ]),
            ),
          ),
        ),
      );
    },
  );
}
