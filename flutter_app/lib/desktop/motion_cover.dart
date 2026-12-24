import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:media_kit/media_kit.dart' hide Track;
import 'package:media_kit_video/media_kit_video.dart';

import '../i18n.dart' show tr;
import '../src/rust/api/core.dart' show Track;
import 'motion_catalog.dart';
import 'music_video.dart';

enum _Mode { cover, canvas, clip }

class MotionCover extends StatefulWidget {
  const MotionCover({
    super.key,
    required this.track,
    required this.playing,
    required this.position,
    required this.child,
  });
  final Track track;
  final bool playing;
  final Duration Function() position;
  final Widget child;
  @override
  State<MotionCover> createState() => _MotionCoverState();
}

class _MotionCoverState extends State<MotionCover> {
  final _sources = <_Mode, Uri>{};
  _Mode? _chosen;
  final _videos = MusicVideoCatalog();
  String? _clipId;
  bool _signInRequired = false;
  late final Future<Uri?> Function(MotionCatalog) _canvas;

  final _failed = <_Mode>{};
  final _refreshing = <_Mode>{};
  bool _started = false;
  MotionCatalog? _canvasJob;

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void didUpdateWidget(MotionCover oldWidget) {
    super.didUpdateWidget(oldWidget);
    _start();
  }

  void _start() {
    if (_started || !widget.playing) return;
    _started = true;
    final t = widget.track;
    var artist = t.artist.trim();
    var title = cleanTitle(t.title);
    final parts = title.split(RegExp(r'\s+[-–—]\s+'));
    if (parts.length == 2 &&
        (parts.first.toLowerCase() == artist.toLowerCase() ||
            (t.source == 'soundcloud' &&
                !RegExp(
                  r'^(live|remix|remaster|slowed|sped up|instrumental|acoustic)',
                  caseSensitive: false,
                ).hasMatch(parts.last)))) {
      artist = parts.first;
      title = parts.last;
    }
    if (artist.isEmpty || title.isEmpty) return;
    _canvas = (c) => c.canvas(artist, title, t.id.split(':').last);
    unawaited(_findCanvas());
    unawaited(_findClip(artist, title, t.durationSec));
  }

  Future<void> _findClip(String artist, String title, double seconds) async {
    await Future<void>.delayed(const Duration(milliseconds: 450));
    if (!mounted) return;
    try {
      final id = await _videos.find(artist, title, seconds);
      if (mounted && id != null) setState(() => _clipId = id);
    } catch (e) {
      debugPrint('Clip lookup failed (${e.runtimeType})');
    }
  }

  Future<void> _findCanvas() async {
    if (!_refreshing.add(_Mode.canvas)) return;
    final job = _canvasJob = MotionCatalog();
    try {
      await Future<void>.delayed(const Duration(milliseconds: 450));
      if (!mounted) return;
      final uri = await _canvas(job).timeout(const Duration(seconds: 45));
      if (mounted && uri != null) {
        _sources[_Mode.canvas] = uri;
        _failed.remove(_Mode.canvas);
      }
    } catch (e) {
      debugPrint('Canvas lookup failed (${e.runtimeType})');
    } finally {
      if (_canvasJob == job) {
        job.close();
        _canvasJob = null;
      }
      if (mounted) setState(() => _refreshing.remove(_Mode.canvas));
    }
  }

  Future<void> _prepareClip(String id) async {
    if (!_refreshing.add(_Mode.clip)) return;
    _signInRequired = false;
    try {
      final uri = await _videos.prepare(
        id,
        refresh: _failed.contains(_Mode.clip),
      );
      if (!mounted) return;
      _sources[_Mode.clip] = uri;
      _failed.remove(_Mode.clip);
    } catch (e) {
      if (mounted) {
        _failed.add(_Mode.clip);
        _signInRequired = e is ClipSignInRequired;
      }
      debugPrint('Clip unavailable (${e.runtimeType})');
    } finally {
      if (mounted) setState(() => _refreshing.remove(_Mode.clip));
    }
  }

  void _select(_Mode option) {
    setState(() => _chosen = option);
    if (option == _Mode.clip &&
        _clipId != null &&
        (!_sources.containsKey(option) || _failed.contains(option))) {
      unawaited(_prepareClip(_clipId!));
    } else if (option == _Mode.canvas && _failed.contains(option)) {
      unawaited(_findCanvas());
    }
  }

  @override
  void dispose() {
    _canvasJob?.close();
    _canvasJob = null;
    _videos.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Canvas can start automatically. A clip starts on explicit selection.
    final mode =
        _chosen ??
        (_sources.containsKey(_Mode.canvas) && !_failed.contains(_Mode.canvas)
            ? _Mode.canvas
            : _Mode.cover);
    return Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        if (_refreshing.contains(mode))
          const _Loading()
        else if (_failed.contains(mode))
          Center(
            child: Material(
              borderRadius: BorderRadius.circular(16),
              color: Colors.black87,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      mode == _Mode.clip && _signInRequired
                          ? tr('YouTube требует входа')
                          : tr('Видео недоступно'),
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: Colors.white),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        IconButton(
                          tooltip: tr('Повторить'),
                          onPressed: () => _select(mode),
                          color: Colors.white,
                          icon: const Icon(Icons.refresh),
                        ),
                        if (mode == _Mode.clip && _clipId != null)
                          IconButton(
                            tooltip: tr('Скопировать ссылку'),
                            color: Colors.white,
                            icon: const Icon(Icons.link),
                            onPressed: () async {
                              await Clipboard.setData(
                                ClipboardData(
                                  text:
                                      'https://www.youtube.com/watch?v=$_clipId',
                                ),
                              );
                              if (context.mounted) {
                                ScaffoldMessenger.maybeOf(context)
                                    ?.showSnackBar(
                                      SnackBar(
                                        content: Text(tr('Ссылка скопирована')),
                                      ),
                                    );
                              }
                            },
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          )
        else if (_sources[mode] case final uri?)
          IgnorePointer(
            child: _SilentVideo(
              key: ValueKey(uri),
              uri: uri,
              loop: mode == _Mode.canvas,
              playing: widget.playing,
              position: widget.position,
              onFailure: () {
                if (mounted) {
                  setState(() {
                    _failed.add(mode);
                  });
                }
              },
            ),
          ),
        if (_clipId != null)
          Positioned(
            bottom: 12,
            left: 0,
            right: 0,
            child: Center(
              child: Material(
                color: Colors.black.withValues(alpha: 0.72),
                borderRadius: BorderRadius.circular(24),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final option in _Mode.values)
                      if (option != _Mode.canvas ||
                          _sources.containsKey(option))
                        IconButton(
                          tooltip: switch (option) {
                            _Mode.cover => tr('Обложка'),
                            _Mode.canvas => 'Canvas',
                            _Mode.clip => tr('Клип'),
                          },
                          style: IconButton.styleFrom(
                            backgroundColor: mode == option
                                ? Colors.white
                                : Colors.transparent,
                            foregroundColor: mode == option
                                ? Colors.black
                                : Colors.white,
                          ),
                          iconSize: 18,
                          onPressed: () => _select(option),
                          icon: Icon(switch (option) {
                            _Mode.cover => Icons.album_outlined,
                            _Mode.canvas => Icons.loop_rounded,
                            _Mode.clip => Icons.movie_outlined,
                          }),
                        ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _Loading extends StatelessWidget {
  const _Loading();

  @override
  Widget build(BuildContext context) => const IgnorePointer(
    child: Center(
      child: CircleAvatar(
        backgroundColor: Colors.black54,
        radius: 24,
        child: SizedBox.square(
          dimension: 22,
          child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
        ),
      ),
    ),
  );
}

class _SilentVideo extends StatefulWidget {
  const _SilentVideo({
    super.key,
    required this.uri,
    required this.loop,
    required this.playing,
    required this.position,
    required this.onFailure,
  });
  final Uri uri;
  final bool loop, playing;
  final Duration Function() position;
  final VoidCallback onFailure;
  @override
  State<_SilentVideo> createState() => _SilentVideoState();
}

class _SilentVideoState extends State<_SilentVideo> {
  Player? _player;
  VideoController? _controller;
  Timer? _timer;
  bool _ready = false, _syncing = false;
  @override
  void initState() {
    super.initState();
    scheduleMicrotask(() {
      if (mounted) unawaited(_open());
    });
  }

  Future<void> _open() async {
    try {
      MediaKit.ensureInitialized();
      final p = _player = Player(
        configuration: const PlayerConfiguration(muted: true),
      );
      final controller = VideoController(p);
      setState(() => _controller = controller);
      await p.setVolume(0).timeout(const Duration(seconds: 8));
      if (!mounted) return;
      await p
          .open(Media(widget.uri.toString()), play: widget.playing)
          .timeout(const Duration(seconds: 15));
      if (!mounted) return;
      await p
          .setAudioTrack(AudioTrack.no())
          .timeout(const Duration(seconds: 8));
      if (widget.loop) await p.setPlaylistMode(PlaylistMode.single);
      if (!mounted) return;
      await controller.waitUntilFirstFrameRendered.timeout(
        const Duration(seconds: 15),
      );
      if (!mounted) return;
      setState(() => _ready = true);
      _timer = Timer.periodic(
        const Duration(milliseconds: 750),
        (_) => _sync(),
      );
      await _sync();
    } catch (_) {
      if (mounted) widget.onFailure();
    }
  }

  Future<void> _sync() async {
    if (!_ready || _syncing || !mounted) return;
    _syncing = true;
    try {
      final p = _player!;
      if (!widget.loop) {
        final target = widget.position();
        if (p.state.duration > Duration.zero && target >= p.state.duration) {
          if (p.state.playing) await p.pause();
          return;
        }
        if ((p.state.position - target).inMilliseconds.abs() > 900) {
          await p.seek(target);
        }
      }
      if (mounted && p.state.playing != widget.playing) {
        await (widget.playing ? p.play() : p.pause());
      }
    } catch (_) {
      if (mounted) widget.onFailure();
    } finally {
      _syncing = false;
    }
  }

  @override
  void didUpdateWidget(_SilentVideo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.playing != oldWidget.playing) unawaited(_sync());
  }

  @override
  void dispose() {
    _timer?.cancel();
    unawaited(_player?.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      if (_controller != null)
        Video(
          controller: _controller!,
          controls: NoVideoControls,
          fit: widget.loop ? BoxFit.cover : BoxFit.contain,
          wakelock: false,
          pauseUponEnteringBackgroundMode: false,
        ),
      if (!_ready) const _Loading(),
    ],
  );
}
