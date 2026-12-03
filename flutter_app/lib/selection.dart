// Picking several tracks at once: hold a track to start, tap others to add them, then
// put them in a playlist, like or unlike them (or drop them from the playlist).
import 'dart:math' as math;
import 'package:flutter/material.dart';

import 'confirm_dialog.dart';
import 'i18n.dart';
import 'library_page.dart' show addManyToPlaylistSheet, playlistsVersion, tracksWord;
import 'main.dart' show audio;
import 'player_extras.dart' show favoritesVersion;
import 'src/rust/api/core.dart';
import 'src/rust/api/library.dart';
import 'together.dart' show Together;
import 'wave_feedback.dart' show WaveFeedback;

class TrackSelection extends ChangeNotifier {
  final Map<String, Track> _picked = {};
  bool _selectAll = false;
  final List<Track> Function()? _allTracks;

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

  void toggle(Track t) {
    if (_selectAll) {
      final all = _allTracks?.call() ?? const <Track>[];
      _selectAll = false;
      for (final item in all) {
        _picked[_key(item)] = item;
      }
    }
    if (_picked.remove(_key(t)) == null) _picked[_key(t)] = t;
    notifyListeners();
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

  void clear() {
    if (!_selectAll && _picked.isEmpty) return;
    _selectAll = false;
    _picked.clear();
    notifyListeners();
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
    final m = ScaffoldMessenger.of(context);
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
      m.showSnackBar(SnackBar(content: Text(done.replaceAll('{n}', tracksWord(ts.length)))));
    } catch (_) {
      m.showSnackBar(SnackBar(content: Text(tr('Не получилось'))));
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
              return Container(
                margin: EdgeInsets.fromLTRB(hMargin, 0, hMargin, 8),
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
                decoration: BoxDecoration(
                  color: cs.secondaryContainer,
                  borderRadius: BorderRadius.circular(28),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.22),
                      blurRadius: 16,
                      offset: const Offset(0, 4),
                    ),
                  ],
                ),
                child: Row(children: [
                  IconButton(style: btnStyle, tooltip: tr('Отмена'), icon: const Icon(Icons.close_rounded), onPressed: selection.clear),
                  const SizedBox(width: 2),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(
                          tr('Выбрано: {n}').replaceAll('{n}', '${selection.count}'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontWeight: FontWeight.w700, color: cs.onSecondaryContainer),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 2),
                  IconButton(
                    style: btnStyle,
                    tooltip: inRoom ? tr('После следующего в комнате') : tr('Следующим'),
                    icon: const Icon(Icons.queue_play_next_rounded),
                    onPressed: () async {
                      final m = ScaffoldMessenger.of(context);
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
                        if (!allLocalInRoom) {
                          final msg = inRoom ? tr('После следующего в комнате: {n}') : tr('Включится следующим: {n}');
                          m.showSnackBar(SnackBar(content: Text(msg.replaceAll('{n}', tracksWord(ts.length)))));
                        }
                      } catch (_) {
                        m.showSnackBar(SnackBar(content: Text(tr('Не получилось'))));
                      }
                    },
                  ),
                  IconButton(
                    style: btnStyle,
                    tooltip: tr('В очередь'),
                    icon: const Icon(Icons.add_to_queue_rounded),
                    onPressed: () async {
                      final m = ScaffoldMessenger.of(context);
                      final ts = selection.picked;
                      if (ts.isEmpty) return;
                      final allLocalInRoom = inRoom && ts.every((t) => t.source == 'local');
                      try {
                        await audio.addToQueue(ts);
                        selection.clear();
                        if (!allLocalInRoom) {
                          m.showSnackBar(SnackBar(content: Text(tr('В очереди: {n}').replaceAll('{n}', tracksWord(ts.length)))));
                        }
                      } catch (_) {
                        m.showSnackBar(SnackBar(content: Text(tr('Не получилось'))));
                      }
                    },
                  ),
                  IconButton(
                    style: btnStyle,
                    tooltip: tr('В плейлист…'),
                    icon: const Icon(Icons.playlist_add_rounded),
                    onPressed: () async {
                      final ts = selection.tracks;
                      if (await addManyToPlaylistSheet(context, ts)) selection.clear();
                    },
                  ),
                  IconButton(
                    style: btnStyle,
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
                    style: btnStyle,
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
                      icon: Icon(Icons.delete_rounded, color: cs.error),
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
