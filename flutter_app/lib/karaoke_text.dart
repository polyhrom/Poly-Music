import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter/scheduler.dart';

import 'audio.dart' show PolyPlayerView;
import 'lyric_hit.dart' show LyricLine, effectiveLyricPositionSec;
import 'lyric_timing.dart';

class KaraokeText extends StatefulWidget {
  final PolyPlayerView player;
  final List<LyricLine> lines;
  final int index;
  final double offsetSec;
  final double tempo;
  final double leadSec;
  final bool smooth;
  final Text child;

  const KaraokeText({
    super.key,
    required this.player,
    required this.lines,
    required this.index,
    required this.offsetSec,
    required this.tempo,
    this.leadSec = .20,
    this.smooth = false,
    required this.child,
  });

  @override
  State<KaraokeText> createState() => _KaraokeTextState();
}

class _KaraokeTextState extends State<KaraokeText>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  late StreamSubscription<bool> _playing;
  late StreamSubscription<Duration> _position;
  late LyricTiming _timing;
  late LyricHighlight _highlight;

  @override
  void initState() {
    super.initState();
    _ticker = createTicker((_) => _update(widget.player.position));
    _configure();
    _listen();
  }

  void _listen() {
    _playing = widget.player.playingStream.listen(_setPlaying);
    _position = widget.player.positionStream.listen(_update);
    _setPlaying(widget.player.playing);
  }

  void _setPlaying(bool playing) {
    if (!playing) _update(widget.player.position);
    _syncTicker(playing);
  }

  void _syncTicker(bool playing) {
    final needed = playing && _highlight.end < widget.child.data!.length;
    if (needed == _ticker.isActive) return;
    if (needed) {
      _ticker.start();
    } else {
      _ticker.stop();
    }
  }

  @override
  void didUpdateWidget(KaraokeText oldWidget) {
    super.didUpdateWidget(oldWidget);
    _configure();
    if (oldWidget.player != widget.player) {
      _playing.cancel();
      _position.cancel();
      _listen();
    }
  }

  void _configure() {
    final lines = widget.lines;
    final i = widget.index;
    _timing = LyricTiming(
      lines[i],
      widget.child.data!,
      i + 1 < lines.length ? lines[i + 1].timeSec : null,
    );
    _highlight = _boundary(widget.player.position);
    _syncTicker(widget.player.playing);
  }

  LyricHighlight _boundary(Duration position) => _timing.highlight(
    effectiveLyricPositionSec(
      position.inMicroseconds / 1e6,
      offsetSec: widget.offsetSec,
      tempo: widget.tempo,
      leadSec: widget.leadSec,
    ),
    smooth: widget.smooth,
  );

  void _update(Duration position) {
    final next = _boundary(position);
    if (_highlight == next) return;
    setState(() => _highlight = next);
    _syncTicker(widget.player.playing);
  }

  @override
  void dispose() {
    _playing.cancel();
    _position.cancel();
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final child = widget.child;
    final text = child.data!;
    final color = child.style!.color!;
    final (:end, :next, :fraction) = _highlight;
    return Text.rich(
      TextSpan(
        children: [
          TextSpan(text: text.substring(0, end)),
          if (next > end)
            TextSpan(
              text: text.substring(end, next),
              style: TextStyle(
                color: color.withValues(alpha: color.a * (.44 + .56 * fraction)),
              ),
            ),
          TextSpan(
            text: text.substring(next),
            style: TextStyle(color: color.withValues(alpha: color.a * .44)),
          ),
        ],
      ),
      semanticsLabel: text,
      style: child.style,
      maxLines: child.maxLines,
      overflow: child.overflow,
    );
  }
}
