// Desktop «История» view matching `V.history` in `server/src/desktop/views.js`:
// header with clear-history button and chronological date-grouped track rows.
import 'dart:async';

import 'package:flutter/material.dart';

import '../confirm_dialog.dart';
import '../history.dart';
import '../i18n.dart';
import '../main.dart' show TrackGroup, audio;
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
}

class _DesktopHistoryViewState extends State<DesktopHistoryView> {
  static List<(Track, DateTime)>? _cached;

  List<(Track, DateTime)>? _entries = _cached;

  @override
  void initState() {
    super.initState();
    widget.nav.addListener(_onChanged);
    historyVersion.addListener(_load);
    unawaited(_load());
  }

  @override
  void dispose() {
    widget.nav.removeListener(_onChanged);
    historyVersion.removeListener(_load);
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    try {
      final list = await listenHistory();
      _cached = list;
      if (mounted) setState(() => _entries = list);
    } catch (_) {
      if (mounted && _entries == null) {
        setState(() => _entries = const []);
      }
    }
  }

  String _dayLabel(DateTime d) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final day = DateTime(d.year, d.month, d.day);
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
    if (!await showPolyConfirmDialog(
      context,
      title: tr('Очистить историю?'),
      message: tr('История прослушиваний на этом устройстве будет удалена.'),
    )) {
      return;
    }
    await clearHistory();
    _cached = const [];
    if (mounted) {
      setState(() => _entries = const []);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('История очищена'))),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context);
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

    return WithSelection(
      allTracks: () => allTracks,
      builder: (context, sel) => CustomScrollView(
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(22, 8, 22, 16),
            sliver: SliverToBoxAdapter(
              child: DesktopCascadeItem(
                index: 0,
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            tr('История'),
                            style: t.textTheme.headlineMedium?.copyWith(
                              fontWeight: FontWeight.w800,
                              letterSpacing: -0.6,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            tr('Что вы слушали'),
                            style: TextStyle(
                              fontSize: 13.5,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (entries != null && entries.isNotEmpty)
                      Tooltip(
                        message: tr('Очистить историю'),
                        child: IconButton.filledTonal(
                          style: ButtonStyle(
                            backgroundColor: WidgetStateProperty.resolveWith((
                              states,
                            ) {
                              if (states.contains(WidgetState.hovered) ||
                                  states.contains(WidgetState.pressed) ||
                                  states.contains(WidgetState.focused)) {
                                return cs.errorContainer;
                              }
                              return cs.surfaceContainerHigh;
                            }),
                            foregroundColor: WidgetStateProperty.resolveWith((
                              states,
                            ) {
                              if (states.contains(WidgetState.hovered) ||
                                  states.contains(WidgetState.pressed) ||
                                  states.contains(WidgetState.focused)) {
                                return cs.error;
                              }
                              return cs.onSurfaceVariant;
                            }),
                          ),
                          onPressed: _clearAll,
                          icon: const Icon(Icons.delete_sweep_rounded, size: 20),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
          if (entries == null)
            const SliverPadding(
              padding: EdgeInsets.symmetric(horizontal: 22),
              sliver: SliverToBoxAdapter(
                child: Padding(
                  padding: EdgeInsets.all(48),
                  child: Center(child: CircularProgressIndicator()),
                ),
              ),
            )
          else if (entries.isEmpty)
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 22),
              sliver: SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 64),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.history_rounded,
                        size: 48,
                        color: cs.onSurfaceVariant,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        tr('Здесь появятся треки, которые ты слушал'),
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ),
            )
          else if (groups.isEmpty)
            SliverPadding(
              padding: const EdgeInsets.symmetric(horizontal: 22),
              sliver: SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 48),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.search_off_rounded, size: 42, color: cs.outline),
                      const SizedBox(height: 10),
                      Text(
                        'Ничего не найдено по запросу «${widget.nav.searchQuery.trim()}»',
                        style: TextStyle(color: cs.onSurfaceVariant),
                      ),
                    ],
                  ),
                ),
              ),
            )
          else
            for (var gi = 0; gi < groups.length; gi++) ...[
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(26, 16, 26, 8),
                sliver: SliverToBoxAdapter(
                  child: Text(
                    groups[gi].$1,
                    style: t.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              ),
              SliverPadding(
                padding: const EdgeInsets.symmetric(horizontal: 22),
                sliver: TrackGroup(
                  sliver: true,
                  tracks: allTracks.sublist(groups[gi].$2, groups[gi].$3),
                  selection: sel,
                  itemWrapper: (k, row) {
                    final idx = groups[gi].$2 + k;
                    return idx < 12
                        ? DesktopCascadeItem(index: 1 + idx, child: row)
                        : row;
                  },
                  onPlay: (k) {
                    tick();
                    audio.playList(allTracks, groups[gi].$2 + k);
                  },
                ),
              ),
            ],
          SliverToBoxAdapter(child: SizedBox(height: sel.active ? 88 : 32)),
        ],
      ),
    );
  }
}
