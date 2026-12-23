// Desktop «История» view adapted to Flow Surface:
// editorial header with subtle pill clear button, uppercase hairline date
// separators, and FlowTrackRowHighlight rows with live active-track sync.
import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:flutter/material.dart';
import '../poly_liquid_loader.dart' show PolyLiquidLoader;

import '../api.dart' show Api;
import '../art.dart';
import '../artist_page.dart' show showTrackMenu;
import '../confirm_dialog.dart';
import '../flow_surface.dart' show FlowTrackRowHighlight;
import '../history.dart';
import '../i18n.dart';
import '../main.dart' show audio;
import '../selection.dart';
import '../settings_page.dart' show tick;
import '../src/rust/api/core.dart';
import 'desktop_motion.dart' show DesktopCascadeItem;
import 'desktop_theme_tokens.dart' show DesktopNavController;

class DesktopHistoryView extends StatefulWidget {
  const DesktopHistoryView({super.key, required this.nav});

  final DesktopNavController nav;

  @override
  State<DesktopHistoryView> createState() => _DesktopHistoryViewState();
}

/// Clears static desktop history cache on sign-out or account switch.
void resetDesktopHistoryMemoryCache() {
  _DesktopHistoryViewState._cached = null;
  _DesktopHistoryViewState._cachedEpoch = -1;
}

class _DesktopHistoryViewState extends State<DesktopHistoryView> {
  static List<(Track, DateTime)>? _cached;
  static int _cachedEpoch = -1;

  List<(Track, DateTime)>? _entries =
      _cachedEpoch == Api.instance.sessionGeneration ? _cached : null;
  int _loadSeq = 0;
  late String _lastSearchQuery = widget.nav.searchQuery;
  StreamSubscription<MediaItem?>? _mediaSub;
  StreamSubscription<bool>? _playingSub;

  @override
  void initState() {
    super.initState();
    widget.nav.addListener(_onChanged);
    historyVersion.addListener(_load);
    try {
      _mediaSub = audio.mediaItem.listen((_) {
        if (mounted) setState(() {});
      });
      _playingSub = audio.player.playingStream.listen((_) {
        if (mounted) setState(() {});
      });
    } catch (_) {}
    unawaited(_load());
  }

  @override
  void didUpdateWidget(covariant DesktopHistoryView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.nav != widget.nav) {
      oldWidget.nav.removeListener(_onChanged);
      _lastSearchQuery = widget.nav.searchQuery;
      widget.nav.addListener(_onChanged);
    }
  }

  @override
  void dispose() {
    widget.nav.removeListener(_onChanged);
    historyVersion.removeListener(_load);
    _mediaSub?.cancel();
    _playingSub?.cancel();
    super.dispose();
  }

  void _onChanged() {
    final next = widget.nav.searchQuery;
    if (next == _lastSearchQuery) return;
    _lastSearchQuery = next;
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    final epoch = Api.instance.sessionGeneration;
    final seq = ++_loadSeq;
    try {
      final list = await listenHistory();
      if (epoch != Api.instance.sessionGeneration || seq != _loadSeq) return;
      _cached = list;
      _cachedEpoch = epoch;
      if (mounted) setState(() => _entries = list);
    } catch (_) {
      if (epoch != Api.instance.sessionGeneration || seq != _loadSeq) return;
      if (mounted && _entries == null) {
        setState(() => _entries = const []);
      }
    }
  }

  String _dayLabel(DateTime d) {
    final now = DateTime.now();
    final today = DateTime.utc(now.year, now.month, now.day);
    final day = DateTime.utc(d.year, d.month, d.day);
    final diff = today.difference(day).inDays;
    if (diff == 0) return tr('Сегодня');
    if (diff == 1) return tr('Вчера');
    const ru = [
      'января',
      'февраля',
      'марта',
      'апреля',
      'мая',
      'июня',
      'июля',
      'августа',
      'сентября',
      'октября',
      'ноября',
      'декабря',
    ];
    const en = [
      'January',
      'February',
      'March',
      'April',
      'May',
      'June',
      'July',
      'August',
      'September',
      'October',
      'November',
      'December',
    ];
    final m = appLang.value == 'ru'
        ? '${d.day} ${ru[d.month - 1]}'
        : '${en[d.month - 1]} ${d.day}';
    return d.year == now.year ? m : '$m ${d.year}';
  }

  Future<void> _clearAll() async {
    tick();
    final epoch = Api.instance.sessionGeneration;
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Очистить историю?'),
      message: tr('История прослушиваний на этом устройстве будет удалена.'),
    )) {
      return;
    }
    if (!mounted || epoch != Api.instance.sessionGeneration) return;
    try {
      await clearHistory();
      if (epoch == Api.instance.sessionGeneration) {
        _cached = const [];
        _cachedEpoch = epoch;
      }
      if (mounted && epoch == Api.instance.sessionGeneration) {
        setState(() => _entries = const []);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('История очищена'))),
        );
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('Не получилось очистить историю'))),
        );
      }
    }
  }

  Track? _safeCurrent() {
    try {
      return audio.current;
    } catch (_) {
      return null;
    }
  }

  bool _safePlaying() {
    try {
      return audio.player.playing;
    } catch (_) {
      return false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.48 : 0.56);
    final inkMute = ink.withValues(alpha: isDark ? 0.36 : 0.42);
    final hairline = ink.withValues(alpha: isDark ? 0.08 : 0.10);

    final entries = _entries;
    final qLower = widget.nav.searchQuery.trim().toLowerCase();

    final filtered = entries == null
        ? const <(Track, DateTime)>[]
        : (qLower.isEmpty
            ? entries
            : [
                for (final e in entries)
                  if (e.$1.title.toLowerCase().contains(qLower) ||
                      e.$1.artist.toLowerCase().contains(qLower))
                    e,
              ]);
    final allTracks = [for (final e in filtered) e.$1];

    final groups = <(String, int, int)>[];
    for (var i = 0; i < filtered.length; i++) {
      final lbl = _dayLabel(filtered[i].$2);
      if (groups.isEmpty || groups.last.$1 != lbl) {
        groups.add((lbl, i, i + 1));
      } else {
        groups[groups.length - 1] = (lbl, groups.last.$2, i + 1);
      }
    }

    final current = _safeCurrent();
    final isPlaying = _safePlaying();

    return WithSelection(
      allTracks: () => allTracks,
      builder: (context, sel) => CustomScrollView(
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(26, 12, 26, 18),
            sliver: SliverToBoxAdapter(
              child: DesktopCascadeItem(
                index: 0,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            tr('ХРОНОЛОГИЯ').toUpperCase(),
                            style: TextStyle(
                              fontSize: 9.5,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 1.8,
                              color: inkMute,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            tr('История'),
                            style: TextStyle(
                              fontSize: 28,
                              fontWeight: FontWeight.w800,
                              letterSpacing: -0.75,
                              height: 1.1,
                              color: ink,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            tr('Что вы слушали'),
                            style: TextStyle(
                              fontSize: 13,
                              color: inkSoft,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (entries != null && entries.isNotEmpty)
                      Material(
                        color: ink.withValues(alpha: isDark ? 0.06 : 0.05),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(999),
                          side: BorderSide(color: hairline, width: 1),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          onTap: _clearAll,
                          borderRadius: BorderRadius.circular(999),
                          hoverColor: ink.withValues(alpha: 0.09),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 15,
                              vertical: 8,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.delete_outline_rounded,
                                  size: 15,
                                  color: ink.withValues(alpha: 0.78),
                                ),
                                const SizedBox(width: 6),
                                Text(
                                  tr('Очистить'),
                                  style: TextStyle(
                                    fontSize: 12.2,
                                    fontWeight: FontWeight.w600,
                                    color: ink.withValues(alpha: 0.84),
                                  ),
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
          if (entries == null)
            const SliverPadding(
              padding: EdgeInsets.symmetric(horizontal: 26),
              sliver: SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.all(48),
                  child: Center(child: PolyLiquidLoader()),
                ),
              ),
            )
          else if (entries.isEmpty)
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 26),
              sliver: SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 64),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.history_rounded,
                        size: 40,
                        color: inkMute,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        tr('Здесь появятся треки, которые ты слушал'),
                        style: TextStyle(fontSize: 13.5, color: inkSoft),
                      ),
                    ],
                  ),
                ),
              ),
            )
          else if (groups.isEmpty)
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 26),
              sliver: SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 48),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.search_off_rounded, size: 38, color: inkMute),
                      const SizedBox(height: 10),
                      Text(
                        appLang.value == 'en'
                            ? 'Nothing found for "${widget.nav.searchQuery.trim()}"'
                            : 'Ничего не найдено по запросу «${widget.nav.searchQuery.trim()}»',
                        style: TextStyle(fontSize: 13.5, color: inkSoft),
                      ),
                    ],
                  ),
                ),
              ),
            )
          else
            for (var gi = 0; gi < groups.length; gi++) ...[
              SliverPadding(
                padding: EdgeInsets.fromLTRB(26, gi == 0 ? 4 : 20, 26, 8),
                sliver: SliverToBoxAdapter(
                  child: Row(
                    children: [
                      Text(
                        groups[gi].$1.toUpperCase(),
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 1.4,
                          color: inkSoft,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Text(
                        '${groups[gi].$3 - groups[gi].$2}',
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: inkMute,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Container(height: 1, color: hairline),
                      ),
                    ],
                  ),
                ),
              ),
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 22),
                sliver: SliverList.builder(
                  itemCount: groups[gi].$3 - groups[gi].$2,
                  itemBuilder: (context, k) {
                    final idx = groups[gi].$2 + k;
                    final track = allTracks[idx];
                    final isCurrent = current != null &&
                        current.id == track.id &&
                        current.source == track.source;
                    final selected = sel.active && sel.has(track);
                    final isLastInGroup = idx == groups[gi].$3 - 1;
                    final row = _FlowHistoryTrackRow(
                      track: track,
                      isCurrent: isCurrent,
                      isPlaying: isCurrent && isPlaying,
                      selected: selected,
                      selectionMode: sel.active,
                      showBottomHairline: !isLastInGroup,
                      onTap: () {
                        if (sel.active) {
                          sel.toggle(track);
                          return;
                        }
                        tick();
                        if (isCurrent) {
                          try {
                            if (isPlaying) {
                              unawaited(audio.pause().catchError((_) {}));
                            } else {
                              unawaited(audio.play().catchError((_) {}));
                            }
                          } catch (_) {}
                        } else {
                          try {
                            unawaited(
                              audio.playList(allTracks, idx).catchError((_) {}),
                            );
                          } catch (_) {}
                        }
                      },
                      onLongPress: () => sel.toggle(track),
                      onMenu: () => showTrackMenu(context, track),
                    );
                    return idx < 12
                        ? DesktopCascadeItem(index: 1 + idx, child: row)
                        : row;
                  },
                ),
              ),
            ],
          SliverToBoxAdapter(child: SizedBox(height: sel.active ? 88 : 36)),
        ],
      ),
    );
  }
}

class _FlowHistoryTrackRow extends StatefulWidget {
  const _FlowHistoryTrackRow({
    required this.track,
    required this.isCurrent,
    required this.isPlaying,
    required this.selected,
    required this.selectionMode,
    required this.showBottomHairline,
    required this.onTap,
    required this.onLongPress,
    required this.onMenu,
  });

  final Track track;
  final bool isCurrent;
  final bool isPlaying;
  final bool selected;
  final bool selectionMode;
  final bool showBottomHairline;
  final VoidCallback onTap;
  final VoidCallback onLongPress;
  final VoidCallback onMenu;

  @override
  State<_FlowHistoryTrackRow> createState() => _FlowHistoryTrackRowState();
}

class _FlowHistoryTrackRowState extends State<_FlowHistoryTrackRow> {
  bool _hovered = false;

  static String _fmtDur(double sec) {
    final s = sec.round();
    if (s <= 0) return '';
    final m = s ~/ 60;
    final rem = (s % 60).toString().padLeft(2, '0');
    return '$m:$rem';
  }

  static String _sourceLabel(String src) {
    switch (src.toLowerCase()) {
      case 'soundcloud':
        return 'SoundCloud';
      case 'youtube':
      case 'ytmusic':
        return 'YouTube';
      case 'spotify':
        return 'Spotify';
      case 'bandcamp':
        return 'Bandcamp';
      case 'vk':
        return 'VK';
      case 'local':
        return tr('Локальный');
      default:
        return src;
    }
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
    final inkSoft = ink.withValues(alpha: isDark ? 0.48 : 0.56);
    final inkMute = ink.withValues(alpha: isDark ? 0.36 : 0.44);
    final t = widget.track;
    final durStr = _fmtDur(t.durationSec);
    final src = _sourceLabel(t.source);
    final sub = t.artist.trim().isNotEmpty
        ? (src.isNotEmpty ? '${t.artist} · $src' : t.artist)
        : src;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onSecondaryTapDown: (_) => widget.onMenu(),
        onLongPress: widget.onLongPress,
        child: FlowTrackRowHighlight(
          active: widget.isCurrent || widget.selected,
          hovered: _hovered,
          radius: 8,
          showBottomHairline: widget.showBottomHairline,
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: widget.onTap,
              borderRadius: BorderRadius.circular(8),
              hoverColor: Colors.transparent,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 9,
                ),
                child: Row(
                  children: [
                    if (widget.selectionMode) ...[
                      Icon(
                        widget.selected
                            ? Icons.check_circle_rounded
                            : Icons.radio_button_unchecked_rounded,
                        size: 18,
                        color: widget.selected ? ink : inkMute,
                      ),
                      const SizedBox(width: 10),
                    ],
                    ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: SizedBox.square(
                        dimension: 42,
                        child: t.artwork != null && t.artwork!.isNotEmpty
                            ? artImage(t.artwork!, size: 42)
                            : ColoredBox(
                                color: ink.withValues(alpha: 0.08),
                                child: Icon(
                                  Icons.music_note_rounded,
                                  size: 18,
                                  color: inkSoft,
                                ),
                              ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            t.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 13.8,
                              fontWeight: widget.isCurrent
                                  ? FontWeight.w800
                                  : FontWeight.w600,
                              color: widget.isCurrent
                                  ? ink
                                  : ink.withValues(alpha: 0.92),
                            ),
                          ),
                          if (sub.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(
                              sub,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: inkSoft,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 12),
                    if (durStr.isNotEmpty)
                      Text(
                        durStr,
                        style: TextStyle(
                          fontSize: 12,
                          color: widget.isCurrent
                              ? ink.withValues(alpha: 0.78)
                              : inkMute,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 30,
                      height: 30,
                      child: IconButton(
                        style: IconButton.styleFrom(
                          padding: EdgeInsets.zero,
                          minimumSize: const Size.square(30),
                          fixedSize: const Size.square(30),
                        ),
                        tooltip: tr('Ещё'),
                        onPressed: widget.onMenu,
                        icon: Icon(
                          Icons.more_horiz_rounded,
                          size: 18,
                          color: _hovered ? ink : inkMute,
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
    );
  }
}
