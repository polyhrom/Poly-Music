// Profile → «Статистика»: tiles on a 2-column grid, each tile has its own look in
// each size (1×1, 2×1, 2×2). In the profile's «Изменить» mode a tile is dragged to
// move it and tapped to change its size. The layout is saved by the caller (own
// profile) and published with the profile, so visitors see the same arrangement.
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'ambient_pulse.dart';
import 'art.dart';
import 'i18n.dart';
import 'profile_model.dart';

/// Tile sizes: small 1×1, wide 2×1, large 2×2.
enum TileSize { s, w, l }

extension on TileSize {
  int get cols => this == TileSize.s ? 1 : 2;
  int get rows => this == TileSize.l ? 2 : 1;
  TileSize get next => TileSize.values[(index + 1) % TileSize.values.length];
}

/// Order + size of every tile, as stored / published (`{"order": [...], "sizes": {...}}`).
class StatsLayout {
  const StatsLayout(this.order, this.sizes);
  final List<String> order;
  final Map<String, TileSize> sizes;

  static const ids = ['listened', 'top', 'dayparts', 'week', 'library'];
  static const defaults = {
    'listened': TileSize.l,
    'top': TileSize.s,
    'dayparts': TileSize.s,
    'week': TileSize.w,
    'library': TileSize.w,
  };
  static const initial = StatsLayout(ids, defaults);

  TileSize sizeOf(String id) => sizes[id] ?? defaults[id] ?? TileSize.s;

  /// Every known tile exactly once, in the saved order (new tiles at the end).
  List<String> get fullOrder => [...order.where(ids.contains), ...ids.where((id) => !order.contains(id))];

  Map<String, dynamic> toJson() => {
        'order': fullOrder,
        'sizes': {for (final id in ids) id: sizeOf(id).name},
      };

  factory StatsLayout.fromJson(Object? j) {
    if (j is! Map) return initial;
    final order = [for (final x in (j['order'] as List? ?? const [])) if (x is String && ids.contains(x)) x];
    final sizes = <String, TileSize>{};
    final raw = j['sizes'];
    if (raw is Map) {
      for (final e in raw.entries) {
        final s = TileSize.values.where((v) => v.name == e.value).firstOrNull;
        if (s != null && e.key is String) sizes[e.key as String] = s;
      }
    }
    return StatsLayout(order.isEmpty ? ids : order, {...defaults, ...sizes});
  }
}

const _unit = 104.0; // baseline row height (412dp @ 1.0x)
const _gap = 10.0;

double _unitFor(double width, double ts) {
  if (width >= 370 && width < 600 && ts <= 1.02) return _unit;
  final scaleBoost = math.max(1.0, ts * 1.08);
  final narrowBoost = width < 280 ? 1.14 : (width < 320 ? 1.08 : (width < 355 ? 1.04 : 1.0));
  return (_unit * math.max(scaleBoost, narrowBoost)).roundToDouble();
}

double _gapFor(double width, double ts) {
  if (width >= 370 && width < 600 && ts <= 1.02) return _gap;
  return width < 310 ? 8.0 : _gap;
}

String _num(num v) {
  final s = v is int || v == v.roundToDouble() && v >= 100 ? '${v.round()}' : v.toStringAsFixed(1);
  final withComma = appLang.value == 'ru' ? s.replaceAll('.', ',') : s;
  // Thin spaces between thousands: 6 230.
  final parts = withComma.split(RegExp('[.,]'));
  final int0 = parts.first.replaceAllMapped(RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ' ');
  return parts.length > 1 ? '$int0${appLang.value == 'ru' ? ',' : '.'}${parts[1]}' : int0;
}

class StatsSection extends StatefulWidget {
  const StatsSection({
    super.key,
    required this.stats,
    required this.layout,
    this.editing = false,
    this.onLayout,
    this.playlists,
    this.likes,
    this.coverUrl,
    this.playing,
  });

  final ProfileStats stats;
  final StatsLayout layout;
  final bool editing;
  /// Own profile: a tile was moved or resized.
  final ValueChanged<StatsLayout>? onLayout;
  final int? playlists;
  final int? likes;
  /// Label of the record: the cover of what's playing (or a favourite).
  final String? coverUrl;
  /// The record spins while this is true.
  final ValueListenable<bool>? playing;

  @override
  State<StatsSection> createState() => _StatsSectionState();
}

class _StatsSectionState extends State<StatsSection> with SingleTickerProviderStateMixin {
  late List<String> _order = widget.layout.fullOrder;
  late Map<String, TileSize> _sizes = {for (final id in StatsLayout.ids) id: widget.layout.sizeOf(id)};
  String? _dragging;
  late final AnimationController _wiggle = AnimationController(vsync: this, duration: const Duration(milliseconds: 260));

  @override
  void initState() {
    super.initState();
    if (widget.editing) _wiggle.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(StatsSection old) {
    super.didUpdateWidget(old);
    if (old.layout != widget.layout && _dragging == null) {
      _order = widget.layout.fullOrder;
      _sizes = {for (final id in StatsLayout.ids) id: widget.layout.sizeOf(id)};
    }
    if (widget.editing && !_wiggle.isAnimating) _wiggle.repeat(reverse: true);
    if (!widget.editing && _wiggle.isAnimating) {
      _wiggle
        ..stop()
        ..value = .5;
    }
  }

  @override
  void dispose() {
    _wiggle.dispose();
    super.dispose();
  }

  List<String> get _visible => [for (final id in _order) if (_hasData(id)) id];

  bool _hasData(String id) {
    final s = widget.stats;
    return switch (id) {
      'week' => (s.weekHours ?? const []).length == 7,
      'top' => s.topArtists.isNotEmpty,
      'dayparts' => (s.dayParts ?? const []).length == 4,
      _ => true,
    };
  }

  void _save() => widget.onLayout?.call(StatsLayout(List.of(_order), Map.of(_sizes)));

  /// Dense placement on 2+ columns: each tile takes the first free spot that fits.
  (Map<String, Rect>, double) _place(double width, double unit, double gap, {bool fill = false}) {
    final cols = width >= 860 ? 4 : (width >= 600 ? 3 : 2);
    final colW = (width - gap * (cols - 1)) / cols;
    final taken = <(int, int)>{};
    final rects = <String, Rect>{};
    final cellOf = <String, (int, int)>{};
    var rowsUsed = 0;
    for (final id in _visible) {
      final s = _sizes[id]!;
      final spanC = math.min(s.cols, cols);
      var placed = false;
      for (var r = 0; !placed; r++) {
        for (var c = 0; c + spanC <= cols && !placed; c++) {
          final cells = [for (var dr = 0; dr < s.rows; dr++) for (var dc = 0; dc < spanC; dc++) (r + dr, c + dc)];
          if (cells.any(taken.contains)) continue;
          taken.addAll(cells);
          rects[id] = Rect.fromLTWH(
            c * (colW + gap),
            r * (unit + gap),
            spanC * colW + (spanC - 1) * gap,
            s.rows * unit + (s.rows - 1) * gap,
          );
          cellOf[id] = (r, c);
          rowsUsed = math.max(rowsUsed, r + s.rows);
          placed = true;
        }
      }
    }
    if (fill) {
      // No holes when just looking: a lone half-width tile spans the free columns on its row.
      for (final id in _visible) {
        final s = _sizes[id]!;
        final spanC = math.min(s.cols, cols);
        if (spanC >= cols) continue;
        final (r, c) = cellOf[id]!;
        if (cols == 2) {
          final other = 1 - c;
          if ([for (var dr = 0; dr < s.rows; dr++) (r + dr, other)].any(taken.contains)) continue;
          final x = rects[id]!;
          rects[id] = Rect.fromLTWH(0, x.top, width, x.height);
        } else {
          var endC = c + spanC;
          while (endC < cols && ![for (var dr = 0; dr < s.rows; dr++) (r + dr, endC)].any(taken.contains)) {
            for (var dr = 0; dr < s.rows; dr++) {
              taken.add((r + dr, endC));
            }
            endC++;
          }
          if (endC > c + spanC) {
            final newSpan = endC - c;
            final x = rects[id]!;
            rects[id] = Rect.fromLTWH(x.left, x.top, newSpan * colW + (newSpan - 1) * gap, x.height);
          }
        }
      }
    }
    return (rects, rowsUsed == 0 ? 0 : rowsUsed * unit + (rowsUsed - 1) * gap);
  }

  void _moveBefore(String id, String target) {
    if (id == target) return;
    final from = _order.indexOf(id), to = _order.indexOf(target);
    if (from < 0 || to < 0 || from == to) return;
    setState(() {
      _order.removeAt(from);
      _order.insert(to, id);
    });
    HapticFeedback.selectionClick();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, c) {
        final ts = MediaQuery.textScalerOf(context).scale(14.0) / 14.0;
        final unit = _unitFor(c.maxWidth, ts);
        final gap = _gapFor(c.maxWidth, ts);
        final (rects, height) = _place(c.maxWidth, unit, gap, fill: !widget.editing);
        return SizedBox(
          height: height,
          child: Stack(clipBehavior: Clip.none, children: [
            for (final id in _visible)
              AnimatedPositioned(
                key: ValueKey(id),
                duration: const Duration(milliseconds: 260),
                curve: Curves.easeOutCubic,
                left: rects[id]!.left,
                top: rects[id]!.top,
                width: rects[id]!.width,
                height: rects[id]!.height,
                child: widget.editing ? _editable(id, rects[id]!.size) : _viewTile(id),
              ),
          ]),
        );
      });

  Widget _tile(String id, TileSize size) => _Tile(
        id: id,
        size: size,
        stats: widget.stats,
        playlists: widget.playlists,
        likes: widget.likes,
        coverUrl: widget.coverUrl,
        playing: widget.playing,
      );

  Widget _viewTile(String id) => GestureDetector(
        onTap: id == 'library' ? null : () => _showDetail(id),
        child: _tile(id, _sizes[id]!),
      );

  Widget _editable(String id, Size size) {
    final tile = _tile(id, _sizes[id]!);
    final cs = Theme.of(context).colorScheme;
    final framed = DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(26),
        border: Border.all(color: cs.outline.withValues(alpha: .7), width: 1.5),
      ),
      child: tile,
    );
    return DragTarget<String>(
      onWillAcceptWithDetails: (d) {
        _moveBefore(d.data, id);
        return true;
      },
      builder: (context, _, _) => LongPressDraggable<String>(
        data: id,
        delay: const Duration(milliseconds: 180),
        onDragStarted: () {
          HapticFeedback.mediumImpact();
          setState(() => _dragging = id);
        },
        onDragEnd: (_) {
          setState(() => _dragging = null);
          _save();
        },
        feedback: SizedBox.fromSize(
          size: size,
          child: Transform.scale(
            scale: 1.04,
            child: Material(color: Colors.transparent, elevation: 12, borderRadius: BorderRadius.circular(26), child: framed),
          ),
        ),
        childWhenDragging: Opacity(opacity: .25, child: framed),
        child: GestureDetector(
          // Tap = next size (1×1 → 2×1 → 2×2 → 1×1).
          onTap: () {
            HapticFeedback.selectionClick();
            setState(() => _sizes[id] = _sizes[id]!.next);
            _save();
          },
          child: Builder(
            builder: (context) {
              final animated = AnimatedBuilder(
                animation: _wiggle,
                builder: (context, child) => Transform.rotate(
                  angle: (_wiggle.value - .5) * .018 * (id.hashCode.isEven ? 1 : -1),
                  child: child,
                ),
                child: Stack(children: [
                  Positioned.fill(child: framed),
                  Positioned(
                    top: 10,
                    right: 10,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                      decoration: BoxDecoration(color: cs.primary, borderRadius: BorderRadius.circular(9)),
                      child: Text(
                        switch (_sizes[id]!) { TileSize.s => '1×1', TileSize.w => '2×1', TileSize.l => '2×2' },
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: cs.onPrimary),
                      ),
                    ),
                  ),
                ]),
              );
              final inTest = WidgetsBinding.instance.runtimeType.toString().contains('Test');
              return (_wiggle.isAnimating && !inTest) ? RepaintBoundary(child: animated) : animated;
            },
          ),
        ),
      ),
    );
  }

  /// Tap in view mode: the tile at full width, in its largest look.
  void _showDetail(String id) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (ctx) {
        final mq = MediaQuery.of(ctx);
        final ts = mq.textScaler.scale(14.0) / 14.0;
        final sheetW = math.min(528.0, mq.size.width - 32);
        final u = _unitFor(sheetW, ts);
        final targetH = u * 2 + _gap + 40;
        final maxH = math.max(180.0, mq.size.height - mq.padding.top - 72);
        return SafeArea(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
            child: SizedBox(height: math.min(targetH, math.max(210.0, maxH)), child: _tile(id, TileSize.l)),
          ),
        );
      },
    );
  }
}

// ───────────────────────── one tile

class _Tile extends StatelessWidget {
  const _Tile({required this.id, required this.size, required this.stats, this.playlists, this.likes, this.coverUrl, this.playing});
  final String id;
  final TileSize size;
  final ProfileStats stats;
  final int? playlists, likes;
  final String? coverUrl;
  final ValueListenable<bool>? playing;

  bool _isBaseline(BuildContext context) {
    final mq = MediaQuery.of(context);
    final ts = mq.textScaler.scale(14.0) / 14.0;
    return mq.size.width >= 405 && mq.size.width < 600 && mq.size.height >= 700 && ts <= 1.02;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(color: cs.surfaceContainer, borderRadius: BorderRadius.circular(26)),
      child: switch (id) {
        'listened' => _listened(context),
        'week' => _week(context),
        'top' => _top(context),
        'dayparts' => _dayparts(context),
        _ => _library(context),
      },
    );
  }

  Widget _label(BuildContext context, IconData icon, String text, {Widget? trailing, double? maxW}) {
    final cs = Theme.of(context).colorScheme;
    if (_isBaseline(context) && maxW == null) {
      return Row(children: [
        Icon(icon, size: 16, color: cs.primary),
        const SizedBox(width: 6),
        Expanded(child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant))),
        ?trailing,
      ]);
    }
    final compact = maxW != null && maxW < 150;
    return Row(children: [
      Icon(icon, size: compact ? 14 : 16, color: cs.primary),
      SizedBox(width: compact ? 4 : 6),
      Expanded(
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: compact ? 11.5 : 12.5, fontWeight: FontWeight.w600, color: cs.onSurfaceVariant),
        ),
      ),
      if (trailing != null) ...[
        const SizedBox(width: 4),
        Flexible(
          flex: 0,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: (maxW ?? 260) * 0.52),
            child: FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerRight, child: trailing),
          ),
        ),
      ],
    ]);
  }

  TextStyle _big(double size, ColorScheme cs) => TextStyle(fontSize: size, fontWeight: FontWeight.w800, height: 1, letterSpacing: -.5, color: cs.onSurface);
  /// What sits under a tile's label: centred in the space left, left-aligned.
  Widget _mid(List<Widget> children) =>
      Expanded(child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: children));

  TextStyle _dim(double size, ColorScheme cs) => TextStyle(fontSize: size, color: cs.onSurfaceVariant, height: 1.2);

  // ── Прослушано: hours, plays — and the record.
  Widget _listened(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final h = stats.hours;
    final whole = h.floor();
    final frac = appLang.value == 'ru' ? ',${((h - whole) * 10).floor()}' : '.${((h - whole) * 10).floor()}';
    final hoursText = Text.rich(TextSpan(children: [
      TextSpan(text: _num(whole), style: _big(size == TileSize.l ? 56 : size == TileSize.w ? 38 : 30, cs)),
      TextSpan(text: '$frac ${tr('ч')}', style: _big(size == TileSize.l ? 24 : 18, cs).copyWith(color: cs.onSurfaceVariant)),
    ]));
    final plays = Text('${_num(stats.plays)} ${tr('прослушиваний')}', maxLines: 1, overflow: TextOverflow.ellipsis, style: _dim(13, cs));
    final week = stats.weekHours;
    final avg = week != null && week.length == 7 ? week.reduce((a, b) => a + b) / 7 : null;

    if (_isBaseline(context)) {
      final record = switch (size) {
        TileSize.l => Positioned(right: -2, top: 20, child: _Record(size: 172, coverUrl: coverUrl, playing: playing, arm: true)),
        TileSize.w => Positioned(right: -46, top: -20, child: _Record(size: 150, coverUrl: coverUrl, playing: playing)),
        TileSize.s => Positioned(right: -34, bottom: -34, child: _Record(size: 92, coverUrl: coverUrl, playing: playing)),
      };
      return Stack(children: [
        record,
        Padding(
          padding: const EdgeInsets.all(14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            _label(context, Icons.headphones_rounded, tr('Прослушано')),
            const Spacer(),
            if (size == TileSize.w)
              Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                hoursText,
                const SizedBox(width: 12),
                Padding(padding: const EdgeInsets.only(bottom: 4), child: Text('${_num(stats.plays)}\n${tr('прослушиваний')}', style: _dim(11.5, cs))),
              ])
            else
              hoursText,
            if (size == TileSize.l) ...[const SizedBox(height: 6), plays],
            if (size == TileSize.l && avg != null) ...[
              const SizedBox(height: 14),
              Text(tr('в среднем'), style: _dim(11.5, cs)),
              Text('${_num(avg)} ${tr('ч/день')}', style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
            ],
          ]),
        ),
      ]);
    }

    return LayoutBuilder(builder: (context, c) {
      final pad = c.maxWidth < 145 ? 10.0 : (c.maxWidth < 185 ? 12.0 : 14.0);
      final innerW = math.max(60.0, c.maxWidth - pad * 2);
      final recL = math.min(172.0, math.min(c.maxWidth * 0.48, c.maxHeight * 0.68)).clamp(92.0, 172.0);
      final recW = math.min(150.0, c.maxWidth * 0.44).clamp(90.0, 150.0);
      final recS = math.min(92.0, math.min(c.maxWidth, c.maxHeight) * 0.72).clamp(58.0, 92.0);
      final record = switch (size) {
        TileSize.l => Positioned(right: -4, top: 18, child: _Record(size: recL, coverUrl: coverUrl, playing: playing, arm: true)),
        TileSize.w => Positioned(right: -recW * 0.31, top: -20, child: _Record(size: recW, coverUrl: coverUrl, playing: playing)),
        TileSize.s => Positioned(right: -recS * 0.37, bottom: -recS * 0.37, child: _Record(size: recS, coverUrl: coverUrl, playing: playing)),
      };
      return Stack(children: [
        record,
        Padding(
          padding: EdgeInsets.all(pad),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            _label(context, Icons.headphones_rounded, tr('Прослушано'), maxW: innerW),
            const SizedBox(height: 4),
            Expanded(
              child: Align(
                alignment: Alignment.bottomLeft,
                child: switch (size) {
                  TileSize.w => FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.bottomLeft,
                      child: ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: innerW),
                        child: Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.end, children: [
                          Flexible(child: FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft, child: hoursText)),
                          const SizedBox(width: 10),
                          Flexible(
                            flex: 0,
                            child: Padding(
                              padding: const EdgeInsets.only(bottom: 3),
                              child: Text('${_num(stats.plays)}\n${tr('прослушиваний')}', maxLines: 2, overflow: TextOverflow.ellipsis, style: _dim(11.5, cs)),
                            ),
                          ),
                        ]),
                      ),
                    ),
                  TileSize.s => FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.bottomLeft, child: hoursText),
                  TileSize.l => FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.bottomLeft,
                      child: ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: innerW),
                        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                          FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft, child: hoursText),
                          const SizedBox(height: 6),
                          plays,
                          if (avg != null) ...[
                            const SizedBox(height: 10),
                            Text(tr('в среднем'), maxLines: 1, overflow: TextOverflow.ellipsis, style: _dim(11.5, cs)),
                            Text('${_num(avg)} ${tr('ч/день')}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w700)),
                          ],
                        ]),
                      ),
                    ),
                },
              ),
            ),
          ]),
        ),
      ]);
    });
  }

  // ── Неделя: bars, the best day highlighted.
  Widget _week(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final w = stats.weekHours!;
    final total = w.reduce((a, b) => a + b);
    final maxV = w.reduce(math.max);
    final best = w.indexOf(maxV);
    final days = appLang.value == 'ru' ? ['пн', 'вт', 'ср', 'чт', 'пт', 'сб', 'вс'] : ['mo', 'tu', 'we', 'th', 'fr', 'sa', 'su'];
    final baseline = _isBaseline(context);
    // Bars fill the height they get: the tallest day takes all of it.
    Widget bars({bool values = false, bool labels = true}) => LayoutBuilder(builder: (context, c) {
          final ts = MediaQuery.textScalerOf(context);
          final reserved = baseline
              ? (labels ? 18.0 : 0) + (values ? 16.0 : 0)
              : (labels ? ts.scale(13.0) + 5.0 : 0.0) + (values ? ts.scale(13.0) + 4.0 : 0.0);
          final barMax = math.max(4.0, c.maxHeight - reserved);
          final barGap = baseline ? 6.0 : (c.maxWidth < 140 ? 3.0 : (c.maxWidth < 210 ? 4.0 : 6.0));
          return Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
            for (var i = 0; i < 7; i++) ...[
              if (i > 0) SizedBox(width: barGap),
              Expanded(
                child: Column(mainAxisAlignment: MainAxisAlignment.end, mainAxisSize: MainAxisSize.min, children: [
                  if (values) ...[
                    baseline
                        ? Text(_num(w[i]), maxLines: 1, style: _dim(10, cs))
                        : FittedBox(fit: BoxFit.scaleDown, child: Text(_num(w[i]), maxLines: 1, style: _dim(10, cs))),
                    const SizedBox(height: 3),
                  ],
                  Container(
                    height: maxV <= 0 ? 4 : math.max(4, barMax * w[i] / maxV),
                    decoration: BoxDecoration(
                      color: i == best && maxV > 0 ? cs.primary : cs.surfaceContainerHighest,
                      borderRadius: BorderRadius.circular(baseline ? 6 : (barGap <= 3 ? 4 : 6)),
                    ),
                  ),
                  if (labels) ...[
                    const SizedBox(height: 4),
                    baseline
                        ? Text(days[i], maxLines: 1, style: _dim(10, cs))
                        : FittedBox(fit: BoxFit.scaleDown, child: Text(days[i], maxLines: 1, style: _dim(10, cs))),
                  ],
                ]),
              ),
            ],
          ]);
        });
    if (baseline) {
      return Padding(
        padding: const EdgeInsets.all(14),
        child: switch (size) {
          TileSize.s => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(context, Icons.bar_chart_rounded, tr('Неделя')),
              _mid([
                Text('${_num(total)} ${tr('ч')}', style: _big(24, cs)),
                const SizedBox(height: 6),
                SizedBox(height: 18, child: bars(labels: false)),
              ]),
            ]),
          TileSize.w => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(context, Icons.bar_chart_rounded, tr('Неделя'), trailing: Text('${_num(total)} ${tr('ч')}', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700))),
              const SizedBox(height: 6),
              Expanded(child: bars()),
            ]),
          TileSize.l => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(context, Icons.bar_chart_rounded, tr('Неделя'),
                  trailing: maxV > 0 ? Text(tr('лучший день — {d}').replaceAll('{d}', days[best]), style: _dim(11.5, cs)) : null),
              const SizedBox(height: 8),
              Text('${_num(total)} ${tr('ч')}', style: _big(34, cs)),
              const SizedBox(height: 10),
              Expanded(child: bars(values: true)),
            ]),
        },
      );
    }
    return LayoutBuilder(builder: (context, c) {
      final pad = c.maxWidth < 145 ? 10.0 : (c.maxWidth < 185 ? 12.0 : 14.0);
      final innerW = math.max(60.0, c.maxWidth - pad * 2);
      return Padding(
        padding: EdgeInsets.all(pad),
        child: switch (size) {
          TileSize.s => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(context, Icons.bar_chart_rounded, tr('Неделя'), maxW: innerW),
              const SizedBox(height: 4),
              Expanded(
                child: LayoutBuilder(builder: (ctx, mc) {
                  final barH = math.min(18.0, math.max(10.0, mc.maxHeight * 0.34));
                  return Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Flexible(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text('${_num(total)} ${tr('ч')}', style: _big(24, cs)),
                      ),
                    ),
                    const SizedBox(height: 4),
                    SizedBox(height: barH, child: bars(labels: false)),
                  ]);
                }),
              ),
            ]),
          TileSize.w => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(
                context,
                Icons.bar_chart_rounded,
                tr('Неделя'),
                maxW: innerW,
                trailing: Text('${_num(total)} ${tr('ч')}', style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700)),
              ),
              const SizedBox(height: 6),
              Expanded(child: bars()),
            ]),
          TileSize.l => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(
                context,
                Icons.bar_chart_rounded,
                tr('Неделя'),
                maxW: innerW,
                trailing: maxV > 0 ? Text(tr('лучший день — {d}').replaceAll('{d}', days[best]), style: _dim(11.5, cs)) : null,
              ),
              const SizedBox(height: 6),
              FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft, child: Text('${_num(total)} ${tr('ч')}', style: _big(34, cs))),
              const SizedBox(height: 8),
              Expanded(child: bars(values: true)),
            ]),
        },
      );
    });
  }

  // ── Топ артистов.
  Widget _top(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final top = stats.topArtists;
    final colors = [cs.tertiary, cs.primary, cs.secondary, cs.tertiaryContainer, cs.primaryContainer];
    Widget avatar(int i, double d) => _ArtistAvatar(name: top[i].$1, size: d, color: colors[i % colors.length]);
    if (_isBaseline(context)) {
      return Padding(
        padding: const EdgeInsets.all(14),
        child: switch (size) {
          TileSize.s => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(context, Icons.mic_rounded, tr('Топ')),
              _mid([
                Row(children: [
                  avatar(0, 36),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(top[0].$1, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
                      Text('${_num(top[0].$2)} ${tr('раз')}', style: _dim(11.5, cs)),
                    ]),
                  ),
                ]),
              ]),
            ]),
          TileSize.w => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(context, Icons.mic_rounded, tr('Топ артистов')),
              const Spacer(),
              Row(children: [
                for (var i = 0; i < math.min(3, top.length); i++) ...[
                  if (i > 0) const SizedBox(width: 10),
                  Expanded(
                    child: Row(children: [
                      avatar(i, 30),
                      const SizedBox(width: 6),
                      Expanded(child: Text(top[i].$1, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700))),
                    ]),
                  ),
                ],
              ]),
            ]),
          TileSize.l => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(context, Icons.mic_rounded, tr('Топ артистов')),
              const SizedBox(height: 10),
              for (var i = 0; i < math.min(4, top.length); i++)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Row(children: [
                      avatar(i, 20),
                      const SizedBox(width: 8),
                      Expanded(child: Text('${i + 1} · ${top[i].$1}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700))),
                      Text(_num(top[i].$2), style: _dim(12, cs)),
                    ]),
                    const SizedBox(height: 4),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(4),
                      child: LinearProgressIndicator(
                        value: top[0].$2 == 0 ? 0 : top[i].$2 / top[0].$2,
                        minHeight: 7,
                        backgroundColor: cs.surfaceContainerHighest,
                        color: i == 0 ? cs.primary : cs.primary.withValues(alpha: .75),
                      ),
                    ),
                  ]),
                ),
            ]),
        },
      );
    }
    return LayoutBuilder(builder: (context, c) {
      final pad = c.maxWidth < 145 ? 10.0 : (c.maxWidth < 185 ? 12.0 : 14.0);
      final innerW = math.max(60.0, c.maxWidth - pad * 2);
      return Padding(
        padding: EdgeInsets.all(pad),
        child: switch (size) {
          TileSize.s => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(context, Icons.mic_rounded, tr('Топ'), maxW: innerW),
              const SizedBox(height: 4),
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Row(children: [
                    avatar(0, c.maxWidth < 145 ? 28 : 34),
                    SizedBox(width: c.maxWidth < 145 ? 6 : 8),
                    Expanded(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: math.max(50.0, innerW - (c.maxWidth < 145 ? 34 : 42))),
                          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Text(top[0].$1, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700)),
                            Text('${_num(top[0].$2)} ${tr('раз')}', maxLines: 1, overflow: TextOverflow.ellipsis, style: _dim(11.5, cs)),
                          ]),
                        ),
                      ),
                    ),
                  ]),
                ),
              ),
            ]),
          TileSize.w => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(context, Icons.mic_rounded, tr('Топ артистов'), maxW: innerW),
              const Spacer(),
              Row(children: [
                for (var i = 0; i < math.min(3, top.length); i++) ...[
                  if (i > 0) SizedBox(width: c.maxWidth < 260 ? 6 : 10),
                  Expanded(
                    child: Row(children: [
                      avatar(i, c.maxWidth < 260 ? 22 : (c.maxWidth < 310 ? 26 : 30)),
                      SizedBox(width: c.maxWidth < 260 ? 4 : 6),
                      Expanded(child: Text(top[i].$1, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: c.maxWidth < 260 ? 11.5 : 12.5, fontWeight: FontWeight.w700))),
                    ]),
                  ),
                ],
              ]),
            ]),
          TileSize.l => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(context, Icons.mic_rounded, tr('Топ артистов'), maxW: innerW),
              const SizedBox(height: 8),
              Expanded(
                child: LayoutBuilder(builder: (ctx, mc) {
                  return FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.topLeft,
                    child: SizedBox(
                      width: mc.maxWidth,
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                        for (var i = 0; i < math.min(4, top.length); i++)
                          Padding(
                            padding: const EdgeInsets.only(bottom: 6),
                            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                              Row(children: [
                                avatar(i, 20),
                                const SizedBox(width: 8),
                                Expanded(child: Text('${i + 1} · ${top[i].$1}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700))),
                                const SizedBox(width: 4),
                                Text(_num(top[i].$2), maxLines: 1, style: _dim(12, cs)),
                              ]),
                              const SizedBox(height: 4),
                              ClipRRect(
                                borderRadius: BorderRadius.circular(4),
                                child: LinearProgressIndicator(
                                  value: top[0].$2 == 0 ? 0 : top[i].$2 / top[0].$2,
                                  minHeight: 7,
                                  backgroundColor: cs.surfaceContainerHighest,
                                  color: i == 0 ? cs.primary : cs.primary.withValues(alpha: .75),
                                ),
                              ),
                            ]),
                          ),
                      ]),
                    ),
                  );
                }),
              ),
            ]),
        },
      );
    });
  }

  // ── Время суток: night, morning, day, evening.
  Widget _dayparts(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final p = stats.dayParts!;
    final names = [tr('Ночь'), tr('Утро'), tr('День'), tr('Вечер')];
    final peakNames = [tr('ночью'), tr('утром'), tr('днём'), tr('вечером')];
    const icons = [Icons.bedtime_rounded, Icons.wb_twilight_rounded, Icons.light_mode_rounded, Icons.nights_stay_rounded];
    final colors = [cs.secondary, cs.surfaceContainerHighest, cs.tertiary, cs.primary];
    final sum = p.fold<double>(0, (a, b) => a + b);
    final frac = [for (final v in p) sum <= 0 ? 0.0 : v / sum];
    final top = frac.indexOf(frac.reduce(math.max));
    String pct(int i) => '${(frac[i] * 100).round()}%';
    if (_isBaseline(context)) {
      return Padding(
        padding: const EdgeInsets.all(14),
        child: switch (size) {
          TileSize.s => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(context, Icons.schedule_rounded, tr('Активность')),
              _mid([
                Row(children: [
                  Icon(icons[top], size: 26, color: colors[top] == cs.surfaceContainerHighest ? cs.onSurface : colors[top]),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(names[top], style: _big(20, cs)),
                      Text(pct(top), style: _dim(11.5, cs)),
                    ]),
                  ),
                ]),
              ]),
            ]),
          TileSize.w => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(context, Icons.schedule_rounded, tr('Активность')),
              const Spacer(),
              ClipRRect(
                borderRadius: BorderRadius.circular(7),
                child: SizedBox(
                  height: 14,
                  child: Row(children: [
                    for (var i = 0; i < 4; i++)
                      if (frac[i] > 0)
                        Expanded(flex: math.max(1, (frac[i] * 1000).round()), child: Container(margin: EdgeInsets.only(right: i < 3 ? 3 : 0), color: colors[i])),
                  ]),
                ),
              ),
              const SizedBox(height: 8),
              Row(children: [
                for (var i = 0; i < 4; i++)
                  Expanded(
                    child: Row(children: [
                      Icon(icons[i], size: 13, color: i == top ? cs.primary : cs.onSurfaceVariant),
                      const SizedBox(width: 3),
                      Text(pct(i), style: TextStyle(fontSize: 11.5, fontWeight: i == top ? FontWeight.w800 : FontWeight.w500, color: i == top ? cs.onSurface : cs.onSurfaceVariant)),
                    ]),
                  ),
              ]),
            ]),
          TileSize.l => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(context, Icons.schedule_rounded, tr('Активность')),
              _mid([
                Text(tr('Чаще всего слушает'), style: _dim(12, cs)),
                const SizedBox(height: 2),
                Row(children: [
                  Icon(icons[top], size: 26, color: cs.primary),
                  const SizedBox(width: 8),
                  Text(peakNames[top], style: _big(26, cs)),
                ]),
                const SizedBox(height: 18),
                for (var i = 0; i < 4; i++)
                  Padding(
                    padding: EdgeInsets.only(top: i == 0 ? 0 : 9),
                    child: Row(children: [
                      Icon(icons[i], size: 16, color: i == top ? cs.primary : cs.onSurfaceVariant),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 52,
                        child: Text(names[i], style: TextStyle(fontSize: 12.5, fontWeight: i == top ? FontWeight.w800 : FontWeight.w500, color: i == top ? cs.onSurface : cs.onSurfaceVariant)),
                      ),
                      Expanded(
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(5),
                          child: LinearProgressIndicator(
                            value: frac[top] <= 0 ? 0 : frac[i] / frac[top],
                            minHeight: 10,
                            backgroundColor: cs.surfaceContainerHighest,
                            color: i == top ? cs.primary : cs.primary.withValues(alpha: .45),
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 42,
                        child: Text(pct(i), textAlign: TextAlign.right, style: TextStyle(fontSize: 12, fontWeight: i == top ? FontWeight.w800 : FontWeight.w500, color: i == top ? cs.onSurface : cs.onSurfaceVariant)),
                      ),
                    ]),
                  ),
              ]),
            ]),
        },
      );
    }
    return LayoutBuilder(builder: (context, c) {
      final pad = c.maxWidth < 145 ? 10.0 : (c.maxWidth < 185 ? 12.0 : 14.0);
      final innerW = math.max(60.0, c.maxWidth - pad * 2);
      final ts = MediaQuery.textScalerOf(context);
      return Padding(
        padding: EdgeInsets.all(pad),
        child: switch (size) {
          TileSize.s => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(context, Icons.schedule_rounded, tr('Активность'), maxW: innerW),
              const SizedBox(height: 4),
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Row(children: [
                    Icon(icons[top], size: c.maxWidth < 145 ? 20 : 24, color: colors[top] == cs.surfaceContainerHighest ? cs.onSurface : colors[top]),
                    SizedBox(width: c.maxWidth < 145 ? 6 : 8),
                    Expanded(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text(names[top], maxLines: 1, style: _big(20, cs)),
                          Text(pct(top), maxLines: 1, style: _dim(11.5, cs)),
                        ]),
                      ),
                    ),
                  ]),
                ),
              ),
            ]),
          TileSize.w => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(context, Icons.schedule_rounded, tr('Активность'), maxW: innerW),
              const Spacer(),
              ClipRRect(
                borderRadius: BorderRadius.circular(7),
                child: SizedBox(
                  height: 14,
                  child: Row(children: [
                    for (var i = 0; i < 4; i++)
                      if (frac[i] > 0)
                        Expanded(flex: math.max(1, (frac[i] * 1000).round()), child: Container(margin: EdgeInsets.only(right: i < 3 ? 3 : 0), color: colors[i])),
                  ]),
                ),
              ),
              const SizedBox(height: 8),
              Row(children: [
                for (var i = 0; i < 4; i++)
                  Expanded(
                    child: Padding(
                      padding: EdgeInsets.only(right: i < 3 ? 3 : 0),
                      child: Row(children: [
                        Icon(icons[i], size: c.maxWidth < 260 ? 11 : 13, color: i == top ? cs.primary : cs.onSurfaceVariant),
                        const SizedBox(width: 2),
                        Flexible(
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerLeft,
                            child: Text(
                              pct(i),
                              maxLines: 1,
                              style: TextStyle(fontSize: 11.5, fontWeight: i == top ? FontWeight.w800 : FontWeight.w500, color: i == top ? cs.onSurface : cs.onSurfaceVariant),
                            ),
                          ),
                        ),
                      ]),
                    ),
                  ),
              ]),
            ]),
          TileSize.l => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              _label(context, Icons.schedule_rounded, tr('Активность'), maxW: innerW),
              const SizedBox(height: 4),
              Expanded(
                child: LayoutBuilder(builder: (ctx, mc) {
                  final nameW = math.min(mc.maxWidth * 0.30, ts.scale(54.0));
                  final pctW = math.min(mc.maxWidth * 0.22, ts.scale(44.0));
                  return Align(
                    alignment: Alignment.centerLeft,
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: SizedBox(
                        width: mc.maxWidth,
                        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Text(tr('Чаще всего слушает'), maxLines: 1, overflow: TextOverflow.ellipsis, style: _dim(12, cs)),
                          const SizedBox(height: 2),
                          Row(children: [
                            Icon(icons[top], size: 24, color: cs.primary),
                            const SizedBox(width: 8),
                            Flexible(child: FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft, child: Text(peakNames[top], style: _big(26, cs)))),
                          ]),
                          const SizedBox(height: 14),
                          for (var i = 0; i < 4; i++)
                            Padding(
                              padding: EdgeInsets.only(top: i == 0 ? 0 : 8),
                              child: Row(children: [
                                Icon(icons[i], size: 16, color: i == top ? cs.primary : cs.onSurfaceVariant),
                                const SizedBox(width: 6),
                                SizedBox(
                                  width: nameW,
                                  child: Text(
                                    names[i],
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 12.5, fontWeight: i == top ? FontWeight.w800 : FontWeight.w500, color: i == top ? cs.onSurface : cs.onSurfaceVariant),
                                  ),
                                ),
                                const SizedBox(width: 4),
                                Expanded(
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(5),
                                    child: LinearProgressIndicator(
                                      value: frac[top] <= 0 ? 0 : frac[i] / frac[top],
                                      minHeight: 10,
                                      backgroundColor: cs.surfaceContainerHighest,
                                      color: i == top ? cs.primary : cs.primary.withValues(alpha: .45),
                                    ),
                                  ),
                                ),
                                SizedBox(
                                  width: pctW,
                                  child: FittedBox(
                                    fit: BoxFit.scaleDown,
                                    alignment: Alignment.centerRight,
                                    child: Text(pct(i), textAlign: TextAlign.right, style: TextStyle(fontSize: 12, fontWeight: i == top ? FontWeight.w800 : FontWeight.w500, color: i == top ? cs.onSurface : cs.onSurfaceVariant)),
                                  ),
                                ),
                              ]),
                            ),
                        ]),
                      ),
                    ),
                  );
                }),
              ),
            ]),
        },
      );
    });
  }

  // ── Библиотека.
  Widget _library(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final items = [
      if (stats.tracksInLibrary != null)
        (stats.tracksInLibrary!, plural(stats.tracksInLibrary!, 'трек', 'трека', 'треков', 'track', 'tracks'), Icons.music_note_rounded),
      if (playlists != null) (playlists!, plural(playlists!, 'плейлист', 'плейлиста', 'плейлистов', 'playlist', 'playlists'), Icons.queue_music_rounded),
      if (likes != null) (likes!, plural(likes!, 'лайк', 'лайка', 'лайков', 'like', 'likes'), Icons.favorite_rounded),
    ];
    if (items.isEmpty) return const SizedBox();
    Widget stat((int, String, IconData) x, double fs, {bool icon = false}) => Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          if (icon) ...[Icon(x.$3, size: 18, color: cs.primary), const SizedBox(height: 6)],
          Text(_num(x.$1), style: _big(fs, cs)),
          const SizedBox(height: 2),
          Text(x.$2, style: _dim(12, cs)),
        ]);
    if (_isBaseline(context)) {
      return Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          _label(context, Icons.library_music_rounded, tr('Библиотека')),
          _mid([
            switch (size) {
              TileSize.s => stat(items.first, 28),
              TileSize.w => Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [for (final x in items) stat(x, 26)]),
              TileSize.l => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                    Text(_num(items.first.$1), style: _big(48, cs)),
                    const SizedBox(width: 8),
                    Padding(padding: const EdgeInsets.only(bottom: 4), child: Text(items.first.$2, style: _dim(14, cs))),
                  ]),
                  const SizedBox(height: 14),
                  Row(children: [
                    for (final (k, x) in items.skip(1).indexed) ...[
                      if (k > 0) const SizedBox(width: 10),
                      Expanded(
                        child: Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(color: cs.surfaceContainerHigh, borderRadius: BorderRadius.circular(18)),
                          child: Row(children: [
                            Container(
                              width: 34,
                              height: 34,
                              decoration: BoxDecoration(color: cs.primaryContainer, shape: BoxShape.circle),
                              child: Icon(x.$3, size: 17, color: cs.onPrimaryContainer),
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                Text(_num(x.$1), style: _big(20, cs)),
                                const SizedBox(height: 2),
                                Text(x.$2, maxLines: 1, overflow: TextOverflow.ellipsis, style: _dim(11.5, cs)),
                              ]),
                            ),
                          ]),
                        ),
                      ),
                    ],
                  ]),
                  if (likes != null && stats.tracksInLibrary != null && stats.tracksInLibrary! > 0) ...[
                    const SizedBox(height: 14),
                    Row(children: [
                      Expanded(child: Text(tr('В любимых'), style: _dim(12, cs))),
                      Text('${(math.min(1, likes! / stats.tracksInLibrary!) * 100).round()}%', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                    ]),
                    const SizedBox(height: 6),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(5),
                      child: LinearProgressIndicator(
                        value: math.min(1, likes! / stats.tracksInLibrary!).toDouble(),
                        minHeight: 8,
                        backgroundColor: cs.surfaceContainerHighest,
                        color: cs.primary,
                      ),
                    ),
                  ],
                ]),
            },
          ]),
        ]),
      );
    }
    return LayoutBuilder(builder: (context, c) {
      final pad = c.maxWidth < 145 ? 10.0 : (c.maxWidth < 185 ? 12.0 : 14.0);
      final innerW = math.max(60.0, c.maxWidth - pad * 2);
      final compactCards = c.maxWidth < 290;
      return Padding(
        padding: EdgeInsets.all(pad),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          _label(context, Icons.library_music_rounded, tr('Библиотека'), maxW: innerW),
          const SizedBox(height: 4),
          Expanded(
            child: LayoutBuilder(builder: (ctx, mc) {
              return Align(
                alignment: Alignment.centerLeft,
                child: switch (size) {
                  TileSize.s => FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft, child: stat(items.first, 28)),
                  TileSize.w => Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        for (final (i, x) in items.indexed) ...[
                          if (i > 0) const SizedBox(width: 6),
                          Flexible(child: FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft, child: stat(x, 26))),
                        ],
                      ],
                    ),
                  TileSize.l => FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerLeft,
                      child: SizedBox(
                        width: mc.maxWidth,
                        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                          Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                            Flexible(child: FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft, child: Text(_num(items.first.$1), style: _big(48, cs)))),
                            const SizedBox(width: 8),
                            Flexible(flex: 0, child: Padding(padding: const EdgeInsets.only(bottom: 4), child: Text(items.first.$2, maxLines: 1, overflow: TextOverflow.ellipsis, style: _dim(14, cs)))),
                          ]),
                          const SizedBox(height: 12),
                          Row(children: [
                            for (final (k, x) in items.skip(1).indexed) ...[
                              if (k > 0) SizedBox(width: compactCards ? 6 : 10),
                              Expanded(
                                child: Container(
                                  padding: EdgeInsets.all(compactCards ? 8 : 12),
                                  decoration: BoxDecoration(color: cs.surfaceContainerHigh, borderRadius: BorderRadius.circular(18)),
                                  child: Row(children: [
                                    Container(
                                      width: compactCards ? 26 : 34,
                                      height: compactCards ? 26 : 34,
                                      decoration: BoxDecoration(color: cs.primaryContainer, shape: BoxShape.circle),
                                      child: Icon(x.$3, size: compactCards ? 14 : 17, color: cs.onPrimaryContainer),
                                    ),
                                    SizedBox(width: compactCards ? 6 : 10),
                                    Expanded(
                                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                        FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft, child: Text(_num(x.$1), style: _big(20, cs))),
                                        const SizedBox(height: 2),
                                        Text(x.$2, maxLines: 1, overflow: TextOverflow.ellipsis, style: _dim(11.5, cs)),
                                      ]),
                                    ),
                                  ]),
                                ),
                              ),
                            ],
                          ]),
                          if (likes != null && stats.tracksInLibrary != null && stats.tracksInLibrary! > 0) ...[
                            const SizedBox(height: 12),
                            Row(children: [
                              Expanded(child: Text(tr('В любимых'), maxLines: 1, overflow: TextOverflow.ellipsis, style: _dim(12, cs))),
                              const SizedBox(width: 6),
                              Text('${(math.min(1, likes! / stats.tracksInLibrary!) * 100).round()}%', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
                            ]),
                            const SizedBox(height: 6),
                            ClipRRect(
                              borderRadius: BorderRadius.circular(5),
                              child: LinearProgressIndicator(
                                value: math.min(1, likes! / stats.tracksInLibrary!).toDouble(),
                                minHeight: 8,
                                backgroundColor: cs.surfaceContainerHighest,
                                color: cs.primary,
                              ),
                            ),
                          ],
                        ]),
                      ),
                    ),
                },
              );
            }),
          ),
        ]),
      );
    });
  }
}

// ───────────────────────── artist avatars

/// Finds an artist's picture by name (set by the app; tests leave it null → letters).
Future<String?> Function(String name)? artistAvatarLookup;

/// Artist name → avatar URL (null = looked up, none). Shared by every tile.
final ValueNotifier<Map<String, String?>> artistAvatars = ValueNotifier({});

void _wantAvatar(String name) {
  final look = artistAvatarLookup;
  if (look == null || artistAvatars.value.containsKey(name)) return;
  Future.microtask(() async {
    if (artistAvatars.value.containsKey(name)) return;
    artistAvatars.value = {...artistAvatars.value, name: null};
    String? url;
    try {
      url = await look(name);
    } catch (_) {}
    if (url != null) artistAvatars.value = {...artistAvatars.value, name: url};
  });
}

class _ArtistAvatar extends StatelessWidget {
  const _ArtistAvatar({required this.name, required this.size, required this.color});
  final String name;
  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    _wantAvatar(name);
    final letter = Text(name.characters.firstOrNull?.toUpperCase() ?? '?',
        style: TextStyle(fontSize: size * .42, fontWeight: FontWeight.w800, color: cs.surface));
    return ValueListenableBuilder(
      valueListenable: artistAvatars,
      builder: (context, m, _) {
        final url = m[name];
        return Container(
          width: size,
          height: size,
          alignment: Alignment.center,
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          child: url == null
              ? letter
              : Image(image: artProvider(url, size: size), width: size, height: size, fit: BoxFit.cover, gaplessPlayback: true, errorBuilder: (_, _, _) => letter),
        );
      },
    );
  }
}

// ───────────────────────── the record

/// A splatter vinyl with the cover as its label; spins while [playing] is true.
/// With [arm], a tonearm rests on the record while playing and lifts off when not.
class _Record extends StatefulWidget {
  const _Record({required this.size, this.coverUrl, this.playing, this.arm = false});
  final double size;
  final String? coverUrl;
  final ValueListenable<bool>? playing;
  final bool arm;

  @override
  State<_Record> createState() => _RecordState();
}

class _RecordState extends State<_Record> {
  final ValueNotifier<double> _turns = ValueNotifier<double>(0.0);

  @override
  void initState() {
    super.initState();
    widget.playing?.addListener(_onPlayingChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncPulse();
  }

  @override
  void didUpdateWidget(_Record old) {
    super.didUpdateWidget(old);
    if (old.playing != widget.playing) {
      old.playing?.removeListener(_onPlayingChanged);
      widget.playing?.addListener(_onPlayingChanged);
      _sync();
    }
  }

  void _onPlayingChanged() => _sync();

  void _onPulse() {
    if (!mounted) return;
    _turns.value = (_turns.value + AmbientPulse.instance.lastDtSec / 5.0) % 1.0;
  }

  void _syncPulse() {
    if (!mounted) return;
    final on = widget.playing?.value ?? false;
    final animOk = !AmbientPulse.isWidgetTest &&
        !MediaQuery.disableAnimationsOf(context) &&
        TickerMode.valuesOf(context).enabled;
    if (on && animOk) {
      AmbientPulse.instance.subscribe(_onPulse, highRate: false);
    } else {
      AmbientPulse.instance.unsubscribe(_onPulse);
    }
  }

  void _sync() {
    _syncPulse();
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.playing?.removeListener(_onPlayingChanged);
    AmbientPulse.instance.unsubscribe(_onPulse);
    _turns.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final d = widget.size;
    final on = widget.playing?.value ?? false;
    final label = d * .345; // the label hole in disc.png
    // Rendered layers (tool/vinyl/*.py): the record turns under a studio light that
    // stays put — the groove highlights (sheen) and the tonearm don't rotate.
    final inTest = WidgetsBinding.instance.runtimeType.toString().contains('Test');
    final discLayers = Stack(alignment: Alignment.center, children: [
      ClipOval(
        child: SizedBox.square(
          dimension: label,
          child: widget.coverUrl != null
              ? Image(image: artProvider(widget.coverUrl!, size: label), fit: BoxFit.cover, gaplessPlayback: true, errorBuilder: (_, _, _) => _labelFallback(cs))
              : _labelFallback(cs),
        ),
      ),
      Container(
        width: label,
        height: label,
        decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: Colors.black.withValues(alpha: .4), width: d * .006)),
      ),
      Image.asset('assets/vinyl/disc.png', width: d, height: d, filterQuality: FilterQuality.medium),
    ]);
    final spinningDisc = ValueListenableBuilder<double>(
      valueListenable: _turns,
      builder: (context, turns, child) => RotationTransition(
        turns: AlwaysStoppedAnimation<double>(turns),
        child: child,
      ),
      child: discLayers,
    );
    final disc = SizedBox.square(
      dimension: d,
      child: Stack(alignment: Alignment.center, children: [
        (on && !inTest) ? RepaintBoundary(child: spinningDisc) : spinningDisc,
        IgnorePointer(child: Image.asset('assets/vinyl/sheen.png', width: d, height: d, filterQuality: FilterQuality.medium)),
        Container(
          width: d * .034,
          height: d * .034,
          decoration: const BoxDecoration(
            shape: BoxShape.circle,
            gradient: RadialGradient(center: Alignment(-.35, -.35), colors: [Color(0xFFEDEBF2), Color(0xFF6F6C77)]),
            boxShadow: [BoxShadow(color: Colors.black54, blurRadius: 2, offset: Offset(.5, 1))],
          ),
        ),
      ]),
    );
    if (!widget.arm) return disc;
    // arm.png: 520×900 px at 300 px per disc radius, pivot at (315, 135); the pivot sits
    // up-right of the record. Playing: the stylus rests on the grooves; paused: it swings off.
    final r = d / 2, k = r / 300;
    return SizedBox(
      width: d * 1.18,
      height: d,
      child: Stack(clipBehavior: Clip.none, children: [
        disc,
        Positioned(
          left: r + .98 * r - 315 * k,
          top: r - .86 * r - 135 * k,
          child: AnimatedRotation(
            turns: on ? 0 : -.05,
            alignment: const Alignment(315 / 520 * 2 - 1, 135 / 900 * 2 - 1),
            duration: const Duration(milliseconds: 900),
            curve: Curves.easeInOutCubic,
            child: Image.asset('assets/vinyl/arm.png', width: 520 * k, height: 900 * k, filterQuality: FilterQuality.medium),
          ),
        ),
      ]),
    );
  }

  Widget _labelFallback(ColorScheme cs) => DecoratedBox(
        decoration: BoxDecoration(gradient: LinearGradient(colors: [cs.primary, cs.tertiary], begin: Alignment.topLeft, end: Alignment.bottomRight)),
        child: Icon(Icons.music_note_rounded, color: cs.onPrimary, size: widget.size * .14),
      );
}
