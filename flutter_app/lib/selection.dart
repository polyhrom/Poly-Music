// Picking several tracks at once: hold a track to start, tap others to add them, then
// put them in a playlist, like or unlike them (or drop them from the playlist).
import 'dart:async' show Timer;
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show HitTestResult, RenderMetaData;
import 'package:flutter/services.dart' show HapticFeedback;

import 'confirm_dialog.dart';
import 'i18n.dart';
import 'library_page.dart' show addManyToPlaylistSheet, playlistsVersion, tracksWord;
import 'main.dart' show audio;
import 'player_extras.dart' show favoritesVersion;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart';
import 'theme.dart' show isFlowSurfacePreset;
import 'together.dart' show Together;
import 'wave_feedback.dart' show WaveFeedback;

/// Attached to each selectable track row via [MetaData] so touch drag-to-select
/// can hit-test tracks cleanly across slivers, groups, and auto-scroll frames.
class TrackSelectionRowMeta {
  const TrackSelectionRowMeta({
    required this.selection,
    required this.track,
    required this.orderedTracks,
  });

  final TrackSelection selection;
  final Track track;
  final List<Track> orderedTracks;
}

class TrackSelection extends ChangeNotifier {
  final Map<String, Track> _picked = {};
  bool _selectAll = false;
  final List<Track> Function()? _allTracks;

  // Drag-to-select range state
  String? _dragAnchorKey;
  String? _dragLastKey;
  bool _dragTarget = true;
  Map<String, Track>? _dragBase;

  // Active touch-drag + edge auto-scroll session
  Timer? _autoScrollTimer;
  ScrollPosition? _dragScrollPos;
  int? _dragViewId;
  Size _dragScreenSize = Size.zero;
  EdgeInsets _dragScreenPad = EdgeInsets.zero;
  Offset _dragLastPos = Offset.zero;
  double _dragScrollSpeed = 0.0;

  TrackSelection({this._allTracks});

  static String _key(Track t) => '${t.source}:${t.id}';

  bool get active => _selectAll || _picked.isNotEmpty;
  int get count => _selectAll ? (_allTracks?.call() ?? const <Track>[]).length : _picked.length;
  List<Track> get tracks => _selectAll
      ? List.of(_allTracks?.call() ?? const <Track>[])
      : _picked.values.toList();
  List<Track> get picked => tracks;
  bool has(Track t) => _selectAll || _picked.containsKey(_key(t));

  bool get allSelected {
    final all = _allTracks?.call() ?? const <Track>[];
    if (all.isEmpty) return _selectAll;
    if (_selectAll) return true;
    return all.every((t) => _picked.containsKey(_key(t)));
  }

  void _materializeSelectAll() {
    if (!_selectAll) return;
    final all = _allTracks?.call() ?? const <Track>[];
    _selectAll = false;
    for (final item in all) {
      _picked[_key(item)] = item;
    }
  }

  void toggle(Track t) {
    _materializeSelectAll();
    if (_picked.remove(_key(t)) == null) _picked[_key(t)] = t;
    notifyListeners();
  }

  /// Starts a range drag-selection anchored at [anchor]. If [anchor] was not
  /// selected, dragging selects everything in the swept range; if it was already
  /// selected, dragging deselects the swept range.
  void startDragSelect(Track anchor) {
    _materializeSelectAll();
    _dragBase = Map<String, Track>.of(_picked);
    final k = _key(anchor);
    _dragAnchorKey = k;
    _dragLastKey = k;
    _dragTarget = !_picked.containsKey(k);
    if (_dragTarget) {
      _picked[k] = anchor;
    } else {
      _picked.remove(k);
    }
    notifyListeners();
  }

  /// Updates the active drag-selection range up to [current]. Returns true if
  /// the swept track changed (for tactile haptic feedback).
  bool updateDragSelect(Track current, List<Track> fallbackOrder) {
    if (_dragAnchorKey == null) {
      startDragSelect(current);
      return true;
    }
    final curKey = _key(current);
    if (curKey == _dragLastKey) return false;
    _dragLastKey = curKey;

    final all = _allTracks?.call();
    final ordered = (all != null && all.isNotEmpty) ? all : fallbackOrder;
    var anchorIdx = -1;
    var curIdx = -1;
    for (var i = 0; i < ordered.length; i++) {
      final k = _key(ordered[i]);
      if (anchorIdx < 0 && k == _dragAnchorKey) anchorIdx = i;
      if (curIdx < 0 && k == curKey) curIdx = i;
      if (anchorIdx >= 0 && curIdx >= 0) break;
    }

    if (anchorIdx >= 0 && curIdx >= 0 && _dragBase != null) {
      _picked
        ..clear()
        ..addAll(_dragBase!);
      final lo = math.min(anchorIdx, curIdx);
      final hi = math.max(anchorIdx, curIdx);
      for (var i = lo; i <= hi; i++) {
        final item = ordered[i];
        final k = _key(item);
        if (_dragTarget) {
          _picked[k] = item;
        } else {
          _picked.remove(k);
        }
      }
    } else {
      if (_dragTarget) {
        _picked[curKey] = current;
      } else {
        _picked.remove(curKey);
      }
    }
    notifyListeners();
    return true;
  }

  void endDragSelect() {
    _dragAnchorKey = null;
    _dragLastKey = null;
    _dragBase = null;
  }

  /// Begins an interactive touch drag-select session with edge auto-scroll.
  void beginDragSession(BuildContext context, Track anchor, Offset globalPosition) {
    _stopAutoScroll();
    _dragScrollPos = Scrollable.maybeOf(context)?.position;
    _dragViewId = View.of(context).viewId;
    _dragScreenSize = MediaQuery.sizeOf(context);
    _dragScreenPad = MediaQuery.paddingOf(context);
    _dragLastPos = globalPosition;
    startDragSelect(anchor);
    _syncAutoScroll(globalPosition);
  }

  /// Advances the drag-select session as the finger moves vertically.
  void updateDragSession(Offset globalPosition) {
    if (_dragAnchorKey == null) return;
    _dragLastPos = globalPosition;
    _hitTestAndSelect(globalPosition);
    _syncAutoScroll(globalPosition);
  }

  /// Ends the drag-select session and stops any active edge auto-scroll.
  void endDragSession() {
    _stopAutoScroll();
    _dragScrollPos = null;
    _dragViewId = null;
    endDragSelect();
  }

  void _hitTestAndSelect(Offset pos) {
    final viewId = _dragViewId;
    if (viewId == null) return;
    try {
      final hitResult = HitTestResult();
      WidgetsBinding.instance.hitTestInView(hitResult, pos, viewId);
      for (final entry in hitResult.path) {
        final target = entry.target;
        if (target is RenderMetaData) {
          final meta = target.metaData;
          if (meta is TrackSelectionRowMeta && identical(meta.selection, this)) {
            if (updateDragSelect(meta.track, meta.orderedTracks)) {
              HapticFeedback.selectionClick();
            }
            return;
          }
        }
      }
    } catch (_) {}
  }

  void _syncAutoScroll(Offset pos) {
    final scrollPos = _dragScrollPos;
    if (scrollPos == null || !scrollPos.hasPixels || !scrollPos.hasContentDimensions) {
      _stopAutoScroll();
      return;
    }
    final topZone = _dragScreenPad.top + 88.0;
    final bottomZone = _dragScreenSize.height - _dragScreenPad.bottom - 132.0;
    double speed = 0.0;
    if (pos.dy > bottomZone) {
      final t = ((pos.dy - bottomZone) / 110.0).clamp(0.15, 1.0);
      speed = 4.5 + 14.5 * t * t;
    } else if (pos.dy < topZone) {
      final t = ((topZone - pos.dy) / 88.0).clamp(0.15, 1.0);
      speed = -(4.5 + 14.5 * t * t);
    }
    _dragScrollSpeed = speed;
    if (speed == 0.0) {
      _stopAutoScroll();
      return;
    }
    _autoScrollTimer ??= Timer.periodic(const Duration(milliseconds: 16), (_) {
      final sp = _dragScrollPos;
      if (_dragAnchorKey == null ||
          sp == null ||
          !sp.hasPixels ||
          !sp.hasContentDimensions ||
          _dragScrollSpeed == 0.0) {
        _stopAutoScroll();
        return;
      }
      final next = (sp.pixels + _dragScrollSpeed)
          .clamp(sp.minScrollExtent, sp.maxScrollExtent);
      if ((next - sp.pixels).abs() > 0.2) {
        sp.jumpTo(next);
        _hitTestAndSelect(_dragLastPos);
      }
    });
  }

  void _stopAutoScroll() {
    _autoScrollTimer?.cancel();
    _autoScrollTimer = null;
    _dragScrollSpeed = 0.0;
  }

  void selectAll() {
    final all = _allTracks?.call() ?? const <Track>[];
    if (all.isNotEmpty) {
      _selectAll = false;
      _picked
        ..clear()
        ..addEntries(all.map((t) => MapEntry(_key(t), t)));
    } else {
      _selectAll = true;
      _picked.clear();
    }
    notifyListeners();
  }

  bool _disposed = false;

  void clear() {
    if (_disposed) return;
    endDragSession();
    if (!_selectAll && _picked.isEmpty) return;
    _selectAll = false;
    _picked.clear();
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _stopAutoScroll();
    super.dispose();
  }
}

/// The action bar shown while tracks are picked. [onRemove] adds «remove from here».
class SelectionBar extends StatelessWidget {
  const SelectionBar({super.key, required this.selection, this.onRemove});
  final TrackSelection selection;
  final Future<void> Function(List<Track> tracks)? onRemove;

  Future<void> _run(
    BuildContext context,
    Future<void> Function(List<Track>) f,
    String done, {
    String? confirmTitle,
    String? confirmText,
  }) async {
    final m = ScaffoldMessenger.maybeOf(context);
    final ts = selection.tracks;
    if (confirmText != null) {
      if (!await showPolyConfirmDialog(
        context,
        title: confirmTitle ?? tr('Подтвердить действие?'),
        message: confirmText.replaceAll('{n}', tracksWord(ts.length)),
      )) {
        return;
      }
    }
    try {
      await f(ts);
      selection.clear();
      if (context.mounted) {
        m?.showSnackBar(SnackBar(content: Text(done.replaceAll('{n}', tracksWord(ts.length)))));
      }
    } catch (_) {
      if (context.mounted) {
        m?.showSnackBar(SnackBar(content: Text(tr('Не получилось'))));
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final screenW = MediaQuery.sizeOf(context).width;
    return Material(
      type: MaterialType.transparency,
      child: SafeArea(
        top: false,
        child: Align(
          alignment: Alignment.bottomCenter,
          heightFactor: 1,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: LayoutBuilder(builder: (context, c) {
              final availW = c.maxWidth.isFinite ? c.maxWidth : screenW;
              final hMargin = availW < 320 ? 6.0 : (availW < 365 ? 8.0 : 12.0);
              final innerW = math.max(200.0, availW - hMargin * 2 - 8.0);
              final btnCount = onRemove != null ? 7 : 6;
              final btnSize = innerW < 305
                  ? 28.0
                  : (innerW < 345
                      ? 31.0
                      : (innerW < 385 ? 34.0 : (innerW < 430 ? 37.0 : 42.0)));
              final icSize = btnSize <= 28
                  ? 16.5
                  : (btnSize <= 31 ? 18.0 : (btnSize <= 34 ? 19.0 : (btnSize <= 37 ? 20.5 : 22.0)));
              final btnStyle = IconButton.styleFrom(
                visualDensity: btnCount >= 6 || innerW < 430 ? VisualDensity.compact : VisualDensity.standard,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                padding: EdgeInsets.zero,
                minimumSize: Size.square(btnSize),
                fixedSize: Size.square(btnSize),
                iconSize: icSize,
              );
              final inRoom = Together.instance.active;
              final isFlow = isFlowSurfacePreset();
              final isDark = Theme.of(context).brightness == Brightness.dark;
              final flowInk = isDark ? const Color(0xFFFFFFFF) : const Color(0xFF101012);
              final flowBg = isDark ? const Color(0xFF000000) : const Color(0xFFF4F3EE);
              final flowDanger = isDark ? const Color(0xFFE5484D) : const Color(0xFFD9383E);
              final flowBtnStyle = isFlow
                  ? btnStyle.copyWith(
                      foregroundColor: WidgetStatePropertyAll(flowInk),
                    )
                  : btnStyle;
              return Container(
                margin: EdgeInsets.fromLTRB(hMargin, 0, hMargin, 8),
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                decoration: BoxDecoration(
                  color: isFlow ? flowBg : cs.secondaryContainer,
                  borderRadius: BorderRadius.circular(isFlow ? 999 : 28),
                  border: isFlow
                      ? Border.all(
                          color: flowInk.withValues(alpha: isDark ? 0.20 : 0.16),
                          width: 1,
                        )
                      : null,
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(
                        alpha: isFlow ? (isDark ? 0.60 : 0.12) : 0.22,
                      ),
                      blurRadius: isFlow ? 22 : 16,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: Row(children: [
                  IconButton(style: flowBtnStyle, tooltip: tr('Отмена'), icon: const Icon(Icons.close_rounded), onPressed: selection.clear),
                  const SizedBox(width: 2),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      heightFactor: 1,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(
                          tr('Выбрано: {n}').replaceAll('{n}', '${selection.count}'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontWeight: FontWeight.w700,
                            color: isFlow ? flowInk : cs.onSecondaryContainer,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 2),
                  IconButton(
                    style: flowBtnStyle,
                    tooltip: inRoom ? tr('После следующего в комнате') : tr('Следующим'),
                    icon: const Icon(Icons.queue_play_next_rounded),
                    onPressed: () async {
                      final m = ScaffoldMessenger.maybeOf(context);
                      final ts = selection.picked;
                      if (ts.isEmpty) return;
                      final allLocalInRoom = inRoom && ts.every((t) => t.source == 'local');
                      try {
                        if (inRoom) {
                          await audio.addToQueue(ts, afterNextInRoom: true);
                        } else {
                          await audio.playNext(ts);
                        }
                        selection.clear();
                        if (!allLocalInRoom && context.mounted) {
                          final msg = inRoom ? tr('После следующего в комнате: {n}') : tr('Включится следующим: {n}');
                          m?.showSnackBar(SnackBar(content: Text(msg.replaceAll('{n}', tracksWord(ts.length)))));
                        }
                      } catch (_) {
                        if (context.mounted) {
                          m?.showSnackBar(SnackBar(content: Text(tr('Не получилось'))));
                        }
                      }
                    },
                  ),
                  IconButton(
                    style: flowBtnStyle,
                    tooltip: tr('В очередь'),
                    icon: const Icon(Icons.add_to_queue_rounded),
                    onPressed: () async {
                      final m = ScaffoldMessenger.maybeOf(context);
                      final ts = selection.picked;
                      if (ts.isEmpty) return;
                      final allLocalInRoom = inRoom && ts.every((t) => t.source == 'local');
                      try {
                        await audio.addToQueue(ts);
                        selection.clear();
                        if (!allLocalInRoom && context.mounted) {
                          m?.showSnackBar(SnackBar(content: Text(tr('В очереди: {n}').replaceAll('{n}', tracksWord(ts.length)))));
                        }
                      } catch (_) {
                        if (context.mounted) {
                          m?.showSnackBar(SnackBar(content: Text(tr('Не получилось'))));
                        }
                      }
                    },
                  ),
                  IconButton(
                    style: flowBtnStyle,
                    tooltip: tr('В плейлист…'),
                    icon: const Icon(Icons.playlist_add_rounded),
                    onPressed: () async {
                      final ts = selection.tracks;
                      if (await addManyToPlaylistSheet(context, ts)) {
                        selection.clear();
                      }
                    },
                  ),
                  IconButton(
                    style: flowBtnStyle,
                    tooltip: tr('В любимые'),
                    icon: const Icon(Icons.favorite_rounded),
                    onPressed: () => _run(context, (ts) async {
                      await likeTracks(tracks: ts);
                      for (final t in ts) {
                        WaveFeedback.note(t.source, t.id, t.title, t.artist, 'like', inWave: false);
                      }
                      favoritesVersion.value++;
                    }, tr('В любимых: {n}')),
                  ),
                  IconButton(
                    style: flowBtnStyle,
                    tooltip: tr('Убрать лайк'),
                    icon: const Icon(Icons.heart_broken_rounded),
                    onPressed: () => _run(
                      context,
                      (ts) async {
                        await unlikeTracks(tracks: ts);
                        for (final t in ts) {
                          WaveFeedback.note(t.source, t.id, t.title, t.artist, 'unlike', inWave: false);
                        }
                        favoritesVersion.value++;
                      },
                      tr('Лайк убран: {n}'),
                      confirmTitle: tr('Убрать лайк?'),
                      confirmText: tr('Убрать лайк у {n}?'),
                    ),
                  ),
                  if (onRemove != null)
                    IconButton(
                      style: btnStyle,
                      tooltip: tr('Удалить'),
                      icon: Icon(Icons.delete_rounded, color: isFlow ? flowDanger : cs.error),
                      onPressed: () => _run(
                        context,
                        (ts) async {
                          await onRemove!(ts);
                          playlistsVersion.value++;
                        },
                        tr('Убрано: {n}'),
                        confirmTitle: tr('Удалить треки?'),
                        confirmText: tr('Удалить {n}?'),
                      ),
                    ),
                ]),
              );
            }),
          ),
        ),
      ),
    );
  }
}

/// Owns a [TrackSelection] for a screen; Back first drops the selection.
/// [allTracks] lets «select all» pick every track on the screen.
class WithSelection extends StatefulWidget {
  const WithSelection({
    super.key,
    required this.builder,
    this.allTracks,
    this.onRemove,
    this.floating = true,
  });
  final Widget Function(BuildContext context, TrackSelection selection) builder;
  final List<Track> Function()? allTracks;
  final Future<void> Function(List<Track> tracks)? onRemove;
  final bool floating;
  @override
  State<WithSelection> createState() => _WithSelectionState();
}

class _WithSelectionState extends State<WithSelection> {
  late final sel = TrackSelection(allTracks: widget.allTracks);

  @override
  void dispose() {
    sel.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: sel,
        builder: (context, _) {
          final child = widget.builder(context, sel);
          return PopScope(
            canPop: !sel.active,
            onPopInvokedWithResult: (didPop, _) {
              if (!didPop) sel.clear();
            },
            child: !widget.floating
                ? child
                : Stack(
                    fit: StackFit.passthrough,
                    children: [
                      child,
                      if (sel.active)
                        Positioned(
                          left: 0,
                          right: 0,
                          bottom: 0,
                          child: SelectionBar(
                            selection: sel,
                            onRemove: widget.onRemove,
                          ),
                        ),
                    ],
                  ),
          );
        },
      );
}
