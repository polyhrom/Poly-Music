import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui show lerpDouble;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import '../poly_liquid_loader.dart' show PolyLiquidLoader;
import 'package:just_audio/just_audio.dart' show LoopMode;

import '../album_page.dart' show openAlbum;
import '../anim_settings.dart'
    show AnimationQuality, animQuality, isAnimationsOff, isReducedMotion;
import '../art.dart' show artImage;
import '../artist_page.dart' show shareTrack, showTrackMenu;
import '../audio.dart' show PolyAudioHandler;
import '../i18n.dart' show tr;
import '../lyric_hit.dart'
    show
        LyricsData,
        cycleTrackLyricsProvider,
        fetchLyricsWithFallback,
        lyricsRevision,
        lyricsTrackKey,
        peekCachedLyrics,
        peekCachedLyricsProvider;
import '../main.dart' show audio;
import '../offline_manager.dart' show OfflineManager;
import '../player_extras.dart' show favoritesVersion;
import '../settings_page.dart' show tick;
import '../smart_wave.dart'
    show markTrackNotInterested, smartWave, toggleTrackFavoriteWithWave;
import '../src/rust/api/core.dart' show Snippet, Track, snippet;
import '../src/rust/api/library.dart' show isFavorite;
import 'desktop_dialogs.dart'
    show
        showDesktopAddToPlaylistDialog,
        showDesktopEqualizerDialog,
        showDesktopSleepDialog;
import 'desktop_motion.dart'
    show
        DesktopScrubRailPainter,
        DesktopSmoothScrollWrapper,
        DesktopTapScale;
import 'desktop_side_panel.dart' show DesktopLyricsView;
import 'desktop_theme_tokens.dart';
import 'motion_cover.dart';
import 'win_platform_service.dart';

PolyAudioHandler? _safeAudio() {
  try {
    return audio;
  } catch (_) {
    return null;
  }
}

bool _isWidgetTest() =>
    WidgetsBinding.instance.runtimeType.toString().contains('Test');

bool _canLoadArtUrl(String? url) {
  if (url == null || url.isEmpty || _isWidgetTest()) return false;
  return url.startsWith('https://') ||
      url.startsWith('http://') ||
      url.startsWith('file://') ||
      url.startsWith('/avatars/');
}

String _fmtSec(double sec) {
  if (!sec.isFinite || sec <= 0) return '0:00';
  final total = sec.round();
  return '${total ~/ 60}:${(total % 60).toString().padLeft(2, '0')}';
}

String _fmtDur(Duration d) {
  if (d.isNegative) return '0:00';
  final total = d.inSeconds;
  return '${total ~/ 60}:${(total % 60).toString().padLeft(2, '0')}';
}

/// Minimalist expanded desktop Now Playing stage (`DesktopNavTab.player`):
/// left unified pod with unobstructed cover art, compact track header (`♡` + `⋯`),
/// slim progress bar beneath the track info, and clean off-cover transport controls;
/// right open borderless synced lyrics stage with soft edge fades.
class DesktopPlayerView extends StatefulWidget {
  const DesktopPlayerView({super.key, required this.nav});

  final DesktopNavController nav;

  @override
  State<DesktopPlayerView> createState() => _DesktopPlayerViewState();
}

/// Backwards-compatible alias kept for existing imports.
class DesktopFullscreenPlayer extends DesktopPlayerView {
  const DesktopFullscreenPlayer({super.key, required super.nav});
}

class _DesktopPlayerViewState extends State<DesktopPlayerView>
    with SingleTickerProviderStateMixin {
  static final Map<String, Snippet?> _snippetCache = <String, Snippet?>{};

  final GlobalKey _podKey = GlobalKey();
  bool _startingWave = false;
  StreamSubscription<MediaItem?>? _mediaSub;
  PolyAudioHandler? _boundHandler;
  Stream<bool>? _playingDistinctStream;

  void _ensurePlayingStream(PolyAudioHandler? handler) {
    if (identical(handler, _boundHandler) &&
        (handler == null || _playingDistinctStream != null)) {
      return;
    }
    _boundHandler = handler;
    _playingDistinctStream = handler?.player.playingStream.distinct();
  }

  String? _snipTrackKey;
  Snippet? _snippet;

  String? _lyrTrackKey;
  bool _hasStageLyrics = false;
  Timer? _lyricsHoldTimer;

  late final AnimationController _stageCtrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 240),
    reverseDuration: const Duration(milliseconds: 190),
  );
  late final CurvedAnimation _stageCurved = CurvedAnimation(
    parent: _stageCtrl,
    curve: const Cubic(0.22, 1.0, 0.36, 1.0),
    reverseCurve: Curves.easeInCubic,
  );
  late final CurvedAnimation _lyricsFade = CurvedAnimation(
    parent: _stageCtrl,
    curve: const Interval(0.14, 1.0, curve: Curves.easeOutCubic),
    reverseCurve: Curves.easeInCubic,
  );

  static bool _hasRenderableLyrics(LyricsData? d) =>
      d != null &&
      !d.instrumental &&
      (d.plain.trim().isNotEmpty ||
          d.synced.any((l) => l.text.trim().isNotEmpty));

  void _syncStageController({bool instant = false}) {
    final target = _hasStageLyrics ? 1.0 : 0.0;
    if (instant || isAnimationsOff) {
      _stageCtrl.value = target;
      return;
    }
    _stageCtrl.duration = Duration(milliseconds: isReducedMotion ? 130 : 240);
    _stageCtrl.reverseDuration =
        Duration(milliseconds: isReducedMotion ? 100 : 190);
    if (_hasStageLyrics) {
      if (_stageCtrl.status != AnimationStatus.forward &&
          _stageCtrl.value < 1.0) {
        _stageCtrl.forward();
      }
    } else {
      if (_stageCtrl.status != AnimationStatus.reverse &&
          _stageCtrl.value > 0.0) {
        _stageCtrl.reverse();
      }
    }
  }

  @override
  void initState() {
    super.initState();
    lyricsRevision.addListener(_onLyricsRevision);
    final handler = _safeAudio();
    _ensurePlayingStream(handler);
    _syncTrackMeta(initial: true);
    if (handler != null) {
      _mediaSub = handler.mediaItem.listen((_) {
        if (mounted) _syncTrackMeta();
      });
    }
  }

  @override
  void didUpdateWidget(covariant DesktopPlayerView oldWidget) {
    super.didUpdateWidget(oldWidget);
    _ensurePlayingStream(_safeAudio());
  }

  @override
  void dispose() {
    _lyricsHoldTimer?.cancel();
    lyricsRevision.removeListener(_onLyricsRevision);
    _mediaSub?.cancel();
    _lyricsFade.dispose();
    _stageCurved.dispose();
    _stageCtrl.dispose();
    super.dispose();
  }

  void _onLyricsRevision() {
    final cur = _safeAudio()?.current;
    final next = cur != null &&
        _hasRenderableLyrics(peekCachedLyrics(cur)?.$1);
    if (next) {
      _lyricsHoldTimer?.cancel();
      _lyricsHoldTimer = null;
    }
    if (next != _hasStageLyrics && mounted) {
      setState(() {
        _hasStageLyrics = next;
        _syncStageController();
      });
    }
  }

  void _prewarmNextTrackLyrics(PolyAudioHandler? handler) {
    if (handler == null || _isWidgetTest()) return;
    final curIdx = handler.player.currentIndex;
    if (curIdx == null || curIdx + 1 >= handler.tracks.length) return;
    final nextTrack = handler.tracks[curIdx + 1];
    if (peekCachedLyrics(nextTrack) != null) return;
    unawaited(fetchLyricsWithFallback(nextTrack).catchError((_) => null));
  }

  void _syncTrackMeta({bool initial = false}) {
    final handler = _safeAudio();
    final cur = handler?.current;
    final tKey = cur == null ? null : '${cur.source}:${cur.id}';
    var dirty = false;
    if (tKey != _snipTrackKey) {
      _snipTrackKey = tKey;
      dirty = true;
      if (cur == null || cur.durationSec <= 0) {
        _snippet = null;
      } else if (_snippetCache.containsKey(tKey)) {
        _snippet = _snippetCache[tKey];
      } else {
        _snippet = null;
        unawaited(_fetchSnippet(tKey!, cur));
      }
    }
    final lKey = cur == null ? null : lyricsTrackKey(cur);
    if (lKey != _lyrTrackKey) {
      _lyrTrackKey = lKey;
      _lyricsHoldTimer?.cancel();
      _lyricsHoldTimer = null;
      dirty = true;
      if (cur == null) {
        _hasStageLyrics = false;
      } else {
        final cached = peekCachedLyrics(cur);
        if (cached != null) {
          _hasStageLyrics = _hasRenderableLyrics(cached.$1);
        } else {
          // Briefly preserve stage split if switching from a track with lyrics while resolving
          // the next track's lyrics, avoiding cover jump-to-center -> snap-back-left flicker.
          if (_hasStageLyrics && !isAnimationsOff && !_isWidgetTest()) {
            final pendingKey = lKey!;
            _lyricsHoldTimer = Timer(const Duration(milliseconds: 260), () {
              if (!mounted || _lyrTrackKey != pendingKey) return;
              if (peekCachedLyrics(cur) == null && _hasStageLyrics) {
                setState(() {
                  _hasStageLyrics = false;
                  _syncStageController();
                });
              }
            });
          } else {
            _hasStageLyrics = false;
          }
          unawaited(_probeLyrics(lKey!, cur));
        }
      }
      _syncStageController(instant: initial);
      _prewarmNextTrackLyrics(handler);
    }
    if (!initial && dirty && mounted) setState(() {});
  }

  Future<void> _probeLyrics(String lKey, Track track) async {
    try {
      final res = await fetchLyricsWithFallback(track);
      _lyricsHoldTimer?.cancel();
      _lyricsHoldTimer = null;
      if (!mounted || _lyrTrackKey != lKey) return;
      final next = _hasRenderableLyrics(res?.$1);
      if (next != _hasStageLyrics) {
        setState(() {
          _hasStageLyrics = next;
          _syncStageController();
        });
      }
    } catch (_) {
      _lyricsHoldTimer?.cancel();
      _lyricsHoldTimer = null;
      if (mounted && _lyrTrackKey == lKey && _hasStageLyrics) {
        setState(() {
          _hasStageLyrics = false;
          _syncStageController();
        });
      }
    }
  }

  Future<void> _switchLyricsProvider(Track track) async {
    final lKey = lyricsTrackKey(track);
    try {
      final liveDur = _safeAudio()?.player.duration;
      final liveDurSec = (liveDur != null && liveDur.inSeconds > 10)
          ? liveDur.inMilliseconds / 1000.0
          : null;
      final res = await cycleTrackLyricsProvider(
        track,
        actualDurationSec: liveDurSec,
      );
      if (!mounted || _lyrTrackKey != lKey) return;
      final effective = res ?? peekCachedLyrics(track);
      final next = _hasRenderableLyrics(effective?.$1);
      setState(() {
        _hasStageLyrics = next;
        _syncStageController();
      });
    } catch (_) {}
  }

  Future<void> _fetchSnippet(String key, Track track) async {
    try {
      final sn = await snippet(
        source: track.source,
        id: track.id,
        durationSec: track.durationSec,
      );
      if (_snippetCache.length > 64) {
        _snippetCache.remove(_snippetCache.keys.first);
      }
      _snippetCache[key] = sn;
      if (mounted && _snipTrackKey == key) {
        setState(() => _snippet = sn);
      }
    } catch (_) {
      _snippetCache[key] = null;
    }
  }

  Future<void> _startWave() async {
    final handler = _safeAudio();
    if (_startingWave || handler == null) return;
    tick();
    setState(() => _startingWave = true);
    try {
      final list = await smartWave();
      if (list.isNotEmpty) {
        await handler.playList(list, 0, more: smartWave, wave: true);
      }
    } catch (_) {
    } finally {
      if (mounted) setState(() => _startingWave = false);
    }
  }

  Future<void> _startTrackWave(PolyAudioHandler handler, Track track) async {
    try {
      final list = await smartWave(seed: track);
      if (list.isEmpty) return;
      final rest = list
          .where((x) => x.source != track.source || x.id != track.id)
          .toList();
      await handler.playList(
        [track, ...rest],
        0,
        more: () => smartWave(seed: track),
        wave: true,
      );
    } catch (_) {}
  }

  Future<void> _markNope(PolyAudioHandler handler, Track track) async {
    tick();
    try {
      await markTrackNotInterested(track);
    } catch (_) {}
    if (!mounted) return;
    final cur = handler.current;
    if (cur == null || cur.source != track.source || cur.id != track.id) {
      return;
    }
    if (handler.tracks.length > 1) {
      unawaited(handler.skipToNext().catchError((_) {}));
    } else {
      unawaited(handler.stop().catchError((_) {}));
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final handler = _safeAudio();
    _ensurePlayingStream(handler);

    if (handler == null) {
      return Material(
        type: MaterialType.transparency,
        child: _buildIdleStage(context, cs),
      );
    }

    return Material(
      type: MaterialType.transparency,
      child: StreamBuilder<MediaItem?>(
        stream: handler.mediaItem,
        initialData: handler.mediaItem.valueOrNull,
        builder: (context, mSnap) => StreamBuilder<bool>(
          stream: _playingDistinctStream,
          initialData: handler.player.playing,
          builder: (context, pSnap) {
            final cur = handler.current;
            final media = mSnap.data;
            final playing = pSnap.data ?? handler.player.playing;
            final artUrl = media?.artUri?.toString() ?? cur?.artwork;
            if (cur == null) {
              return _buildIdleStage(context, cs);
            }
            return _buildWideOrNarrowStage(
              context,
              cs: cs,
              handler: handler,
              track: cur,
              artUrl: artUrl,
              playing: playing,
            );
          },
        ),
      ),
    );
  }

  Widget _buildIdleStage(BuildContext context, ColorScheme cs) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final side = math
            .min(constraints.maxHeight * 0.42, constraints.maxWidth * 0.40)
            .clamp(180.0, 260.0);
        return SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(28, 24, 28, 28),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: math.max(0.0, constraints.maxHeight - 52),
            ),
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 440),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: side,
                      height: side,
                      decoration: BoxDecoration(
                        color: cs.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(28),
                        border: Border.all(
                          color: cs.onSurface.withValues(alpha: 0.09),
                        ),
                      ),
                      alignment: Alignment.center,
                      child: Icon(
                        Icons.music_note_rounded,
                        size: side * 0.40,
                        color: cs.outline,
                      ),
                    ),
                    const SizedBox(height: 24),
                    Text(
                      tr('Ничего не играет'),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 26,
                        fontWeight: FontWeight.w800,
                        letterSpacing: -0.6,
                        color: cs.onSurface,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      tr('Включите любой трек или запустите свою волну'),
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 14,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 22),
                    DesktopTapScale(
                      pressedScale: 0.95,
                      hoverScale: 1.03,
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(
                          shape: const StadiumBorder(),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 24,
                            vertical: 15,
                          ),
                        ),
                        onPressed: _startingWave ? null : _startWave,
                        icon: _startingWave
                            ? SizedBox.square(
                                dimension: 18,
                                child: PolyLiquidLoader(
                                  strokeWidth: 2.2,
                                  color: cs.onPrimary,
                                ),
                              )
                            : const Icon(Icons.play_arrow_rounded, size: 22),
                        label: Text(
                          tr('Моя волна'),
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildWideOrNarrowStage(
    BuildContext context, {
    required ColorScheme cs,
    required PolyAudioHandler handler,
    required Track track,
    required String? artUrl,
    required bool playing,
  }) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        final h = constraints.maxHeight;
        final wide = w >= 860;
        final showLyrics = _hasStageLyrics;

        if (!wide) {
          final side = showLyrics
              ? math.min(h * 0.34, w * 0.62).clamp(180.0, 300.0)
              : math
                  .min((h - 210).clamp(190.0, 410.0), w * 0.66)
                  .clamp(190.0, 410.0);
          final lyricsHeight = (h * 0.36).clamp(220.0, 320.0);
          return SingleChildScrollView(
            padding: showLyrics
                ? const EdgeInsets.fromLTRB(20, 12, 20, 28)
                : const EdgeInsets.fromLTRB(24, 16, 24, 24),
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minHeight: math.max(0.0, h - 40),
              ),
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    KeyedSubtree(
                      key: _podKey,
                      child: _buildLeftPlayerPod(
                        context,
                        cs: cs,
                        handler: handler,
                        track: track,
                        artUrl: artUrl,
                        playing: playing,
                        side: side,
                      ),
                    ),
                    if (showLyrics) ...[
                      const SizedBox(height: 22),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 520),
                        child: SizedBox(
                          height: lyricsHeight,
                          child: DesktopLyricsView(
                            key: ValueKey('np_lyr_${lyricsTrackKey(track)}'),
                            track: track,
                            stage: true,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          );
        }

        final centeredSide = math
            .min((h - 210).clamp(190.0, 410.0), w * 0.36)
            .clamp(190.0, 410.0);
        final colGap = (w * 0.056).clamp(36.0, 88.0);
        final hPad = (w * 0.045).clamp(28.0, 76.0);
        final innerW = math.max(centeredSide, w - hPad * 2);
        final lyricsHeight = (h - 56).clamp(300.0, 680.0);
        final availCols = math.max(120.0, innerW - colGap);
        final leftColW = availCols * (96.0 / 204.0);
        final rightColW = math.min(580.0, availCols * (108.0 / 204.0));
        final splitSide = math
            .min(
              math.min((h - 210).clamp(190.0, 390.0), w * 0.31),
              leftColW,
            )
            .clamp(190.0, 390.0);
        final animOff =
            isAnimationsOff || MediaQuery.disableAnimationsOf(context);
        final podLeftCentered = math.max(0.0, (innerW - centeredSide) * 0.5);
        final podLeftSplit = math.max(0.0, leftColW - splitSide);
        final artDecodeSize = math.min(centeredSide, 384.0);

        final cachedLyrics = RepaintBoundary(
          child: SizedBox(
            height: lyricsHeight,
            child: DesktopLyricsView(
              key: ValueKey('np_lyr_${lyricsTrackKey(track)}'),
              track: track,
              stage: true,
            ),
          ),
        );

        return AnimatedBuilder(
          animation: _stageCtrl,
          child: cachedLyrics,
          builder: (context, lyricsWidget) {
            final t = animOff
                ? (showLyrics ? 1.0 : 0.0)
                : _stageCurved.value.clamp(0.0, 1.0);
            final activeSide =
                ui.lerpDouble(centeredSide, splitSide, t) ?? splitSide;
            final podLeft =
                ui.lerpDouble(podLeftCentered, podLeftSplit, t) ?? podLeftSplit;

            // Use real layout sizing & padding (never Transform.scale > 1) so
            // the pod's painted bounds match Stack/Align/ScrollView hit-test
            // bounds across all window resolutions (fixes dead bottom half of
            // transport buttons at e.g. 1280x820).
            final podWidget = RepaintBoundary(
              child: KeyedSubtree(
                key: _podKey,
                child: _buildLeftPlayerPod(
                  context,
                  cs: cs,
                  handler: handler,
                  track: track,
                  artUrl: artUrl,
                  playing: playing,
                  side: activeSide,
                  artDecodeSize: artDecodeSize,
                ),
              ),
            );

            return SingleChildScrollView(
              padding: EdgeInsets.fromLTRB(hPad, 16, hPad, 24),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  minHeight: math.max(0.0, h - 40),
                ),
                child: Center(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      minHeight: t > 0.001 ? lyricsHeight : 0.0,
                    ),
                    child: SizedBox(
                      width: innerW,
                      child: Stack(
                        alignment: Alignment.centerLeft,
                        children: [
                          Align(
                            alignment: Alignment.centerLeft,
                            child: Padding(
                              padding: EdgeInsets.only(left: podLeft),
                              child: podWidget,
                            ),
                          ),
                          if (t > 0.001)
                            Positioned(
                              left: leftColW + colGap,
                              width: rightColW,
                              child: IgnorePointer(
                                ignoring: t < 0.5,
                                child: Transform.translate(
                                  offset: Offset((1.0 - t) * 18.0, 0.0),
                                  child: animOff
                                      ? lyricsWidget
                                      : FadeTransition(
                                          opacity: _lyricsFade,
                                          child: lyricsWidget,
                                        ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildLeftPlayerPod(
    BuildContext context, {
    required ColorScheme cs,
    required PolyAudioHandler handler,
    required Track track,
    required String? artUrl,
    required bool playing,
    required double side,
    double? artDecodeSize,
  }) {
    final titleSize = side < 260 ? 19.0 : 22.0;
    final fadeMs = isAnimationsOff ? 0 : (isReducedMotion ? 110 : 210);
    final trackMeta = Column(
      key: ValueKey('np_meta_${track.source}_${track.id}'),
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        _ClickableAlbumTitleLink(
          title: track.title,
          fontSize: titleSize,
          onTap: () {
            tick();
            openAlbum(context, track, nav: widget.nav);
          },
        ),
        if (track.artist.trim().isNotEmpty) ...[
          const SizedBox(height: 3),
          _ClickableArtistLink(
            artist: track.artist,
            onTap: () {
              tick();
              widget.nav.openArtistView(
                track.artist,
                source: track.source,
              );
            },
          ),
        ],
      ],
    );

    return SizedBox(
      width: side,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          _PlayerCoverCard(
            handler: handler,
            track: track,
            artUrl: artUrl,
            side: side,
            decodeSize: artDecodeSize,
            playing: playing,
          ),
          const SizedBox(height: 18),
          if (handler.isWave) ...[
            Text(
              tr('МОЯ ВОЛНА').toUpperCase(),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.1,
                color: cs.primary.withValues(alpha: 0.88),
              ),
            ),
            const SizedBox(height: 4),
          ],
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: fadeMs == 0
                    ? trackMeta
                    : AnimatedSwitcher(
                        duration: Duration(milliseconds: fadeMs),
                        switchInCurve: Curves.easeOutCubic,
                        switchOutCurve: Curves.easeInCubic,
                        layoutBuilder: (cur, prev) => Stack(
                          alignment: Alignment.centerLeft,
                          children: [...prev, ?cur],
                        ),
                        child: trackMeta,
                      ),
              ),
              const SizedBox(width: 8),
              _CoverFavoriteAction(track: track),
              const SizedBox(width: 2),
              _buildMoreMenuButton(
                context,
                cs: cs,
                handler: handler,
                track: track,
              ),
            ],
          ),
          const SizedBox(height: 14),
          _PlayerScrubSection(
            key: ValueKey('${track.source}:${track.id}'),
            handler: handler,
            track: track,
            snippetData: _snippet,
          ),
          const SizedBox(height: 8),
          _MinimalTransportRow(
            handler: handler,
            track: track,
            playing: playing,
          ),
        ],
      ),
    );
  }

  Widget _buildMoreMenuButton(
    BuildContext context, {
    required ColorScheme cs,
    required PolyAudioHandler handler,
    required Track track,
  }) {
    final sleepActive =
        handler.sleepAt != null || handler.sleepAfterTracks != null;
    return DesktopTapScale(
      pressedScale: 0.92,
      child: SizedBox.square(
        dimension: 34,
        child: Material(
          type: MaterialType.transparency,
          shape: const CircleBorder(),
          clipBehavior: Clip.antiAlias,
          child: PopupMenuButton<String>(
            tooltip: tr('Ещё'),
            padding: EdgeInsets.zero,
            iconSize: 20,
            constraints: const BoxConstraints(minWidth: 230, maxWidth: 420),
            color: DesktopTokens.menuSurface(context),
          surfaceTintColor: Colors.transparent,
          elevation: 12,
          shadowColor: Colors.black.withValues(alpha: 0.60),
          shape: DesktopTokens.menuShape(context),
          icon: Icon(
            Icons.more_horiz_rounded,
            size: 20,
            color: cs.onSurfaceVariant,
          ),
          onSelected: (action) {
            tick();
            switch (action) {
              case 'nope':
                unawaited(_markNope(handler, track));
              case 'wave':
                unawaited(_startTrackWave(handler, track));
              case 'playlist':
                unawaited(showDesktopAddToPlaylistDialog(context, [track]));
              case 'artist':
                if (track.artist.trim().isNotEmpty) {
                  widget.nav.openArtistView(track.artist, source: track.source);
                }
              case 'share':
                shareTrack(track);
              case 'sleep':
                unawaited(
                  showDesktopSleepDialog(context).then((_) {
                    if (mounted) setState(() {});
                  }),
                );
              case 'eq':
                unawaited(showDesktopEqualizerDialog(context));
              case 'switch_lyrics_provider':
                unawaited(_switchLyricsProvider(track));
              case 'track_menu':
                showTrackMenu(context, track);
            }
          },
          itemBuilder: (_) {
            final curProv = peekCachedLyricsProvider(track);
            return [
              PopupMenuItem<String>(
                value: 'nope',
                child: Row(
                  children: [
                    const Icon(Icons.block_rounded, size: 18),
                    const SizedBox(width: 10),
                    Flexible(
                      child: Text(
                        tr('Не интересно'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
              PopupMenuItem<String>(
                value: 'wave',
                child: Row(
                  children: [
                    const Icon(Icons.waves_rounded, size: 18),
                    const SizedBox(width: 10),
                    Flexible(
                      child: Text(
                        tr('Волна по треку'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
              PopupMenuItem<String>(
                value: 'playlist',
                child: Row(
                  children: [
                    const Icon(Icons.playlist_add_rounded, size: 18),
                    const SizedBox(width: 10),
                    Flexible(
                      child: Text(
                        tr('Добавить в плейлист'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
              if (track.artist.trim().isNotEmpty)
                PopupMenuItem<String>(
                  value: 'artist',
                  child: Row(
                    children: [
                      const Icon(Icons.person_outline_rounded, size: 18),
                      const SizedBox(width: 10),
                      Flexible(
                        child: Text(
                          tr('Исполнитель'),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                ),
              PopupMenuItem<String>(
                value: 'share',
                child: Row(
                  children: [
                    const Icon(Icons.share_rounded, size: 18),
                    const SizedBox(width: 10),
                    Flexible(
                      child: Text(
                        tr('Поделиться'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
              const PopupMenuDivider(),
              PopupMenuItem<String>(
                value: 'switch_lyrics_provider',
                child: Row(
                  children: [
                    const Icon(Icons.lyrics_outlined, size: 18),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        tr('Сменить провайдера текста'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (curProv != null) ...[
                      const SizedBox(width: 8),
                      Text(
                        curProv,
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              PopupMenuItem<String>(
                value: 'sleep',
                child: Row(
                  children: [
                    Icon(
                      Icons.bedtime_rounded,
                      size: 18,
                      color: sleepActive ? cs.primary : null,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        tr('Таймер сна'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
              PopupMenuItem<String>(
                value: 'eq',
                child: Row(
                  children: [
                    const Icon(Icons.equalizer_rounded, size: 18),
                    const SizedBox(width: 10),
                    Flexible(
                      child: Text(
                        tr('Эквалайзер'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
              PopupMenuItem<String>(
                value: 'track_menu',
                child: Row(
                  children: [
                    const Icon(Icons.tune_rounded, size: 18),
                    const SizedBox(width: 10),
                    Flexible(
                      child: Text(
                        tr('Все действия с треком…'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ),
            ];
          },
        ),
        ),
      ),
    );
  }
}

class _PlayerCoverCard extends StatelessWidget {
  const _PlayerCoverCard({
    required this.handler,
    required this.track,
    required this.artUrl,
    required this.side,
    this.decodeSize,
    required this.playing,
  });

  final PolyAudioHandler handler;
  final Track track;
  String get trackKey => '${track.source}:${track.id}';
  final String? artUrl;
  final double side;
  final double? decodeSize;
  final bool playing;

  void _onPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent ||
        DesktopSmoothScrollWrapper.isSyntheticEvent(event)) {
      return;
    }
    final delta = event.scrollDelta.dy < 0 ? 0.05 : -0.05;
    final next = (handler.masterVolume.value + delta).clamp(0.0, 1.0);
    unawaited(handler.setMasterVolume(next));
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final canArt = _canLoadArtUrl(artUrl);
    final cornerRadius = (side * 0.062).clamp(18.0, 26.0);

    return ValueListenableBuilder<AnimationQuality>(
      valueListenable: animQuality,
      builder: (context, q, _) {
        final smooth =
            q == AnimationQuality.smooth &&
            !MediaQuery.disableAnimationsOf(context);
        final artwork = AnimatedSwitcher(
          duration: isAnimationsOff
              ? Duration.zero
              : Duration(milliseconds: isReducedMotion ? 110 : 210),
          switchInCurve: Curves.easeOutCubic,
          switchOutCurve: Curves.easeInCubic,
          child: canArt
              ? KeyedSubtree(
                  key: ValueKey('art_${artUrl!}'),
                  child: Padding(
                    padding: const EdgeInsets.all(0.5),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(
                        math.max(0.0, cornerRadius - 0.5),
                      ),
                      child: SizedBox.expand(
                        child: artImage(
                          artUrl!,
                          size: decodeSize ?? math.min(side, 384),
                        ),
                      ),
                    ),
                  ),
                )
              : Center(
                  key: ValueKey('noart_$trackKey'),
                  child: Icon(
                    Icons.music_note_rounded,
                    size: side * 0.30,
                    color: cs.onSurfaceVariant.withValues(alpha: 0.55),
                  ),
                ),
        );
        final card = GestureDetector(
          onTap: () {
            tick();
            if (playing) {
              handler.pause();
            } else {
              handler.play();
            }
          },
          child: Container(
            width: side,
            height: side,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(cornerRadius),
              color: cs.surfaceContainerHigh,
              boxShadow: smooth
                  ? [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.28),
                        blurRadius: 24,
                        offset: const Offset(0, 12),
                      ),
                    ]
                  : const [],
            ),
            foregroundDecoration: BoxDecoration(
              borderRadius: BorderRadius.circular(cornerRadius),
              border: Border.all(
                color: cs.onSurface.withValues(alpha: 0.08),
                width: 1.0,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: !smooth || _isWidgetTest() || track.source == 'local'
                ? artwork
                : MotionCover(
                    key: ValueKey(trackKey),
                    track: track,
                    playing: playing,
                    position: () => handler.player.position,
                    child: artwork,
                  ),
          ),
        );

        return RepaintBoundary(
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: Listener(
              onPointerSignal: _onPointerSignal,
              child: smooth
                  ? AnimatedScale(
                      scale: playing ? 1.0 : 0.975,
                      duration: const Duration(milliseconds: 260),
                      curve: Curves.easeOutCubic,
                      child: card,
                    )
                  : card,
            ),
          ),
        );
      },
    );
  }
}

class _MinimalTransportRow extends StatelessWidget {
  const _MinimalTransportRow({
    required this.handler,
    required this.track,
    required this.playing,
  });

  final PolyAudioHandler handler;
  final Track track;
  final bool playing;

  Widget _ghostTransportBtn(
    BuildContext context, {
    String? tooltip,
    required IconData icon,
    required double iconSize,
    required double boxSize,
    required Color color,
    required VoidCallback onTap,
    bool dot = false,
  }) {
    final cs = Theme.of(context).colorScheme;
    final button = DesktopTapScale(
      pressedScale: 0.90,
      child: Material(
        type: MaterialType.transparency,
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          customBorder: const CircleBorder(),
          hoverColor: cs.onSurface.withValues(alpha: 0.08),
          onTap: onTap,
          child: SizedBox(
            width: boxSize,
            height: boxSize,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Icon(icon, size: iconSize, color: color),
                if (dot)
                  Positioned(
                    bottom: 3,
                    child: Container(
                      width: 3.5,
                      height: 3.5,
                      decoration: BoxDecoration(
                        color: cs.primary,
                        shape: BoxShape.circle,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    if (tooltip == null || tooltip.isEmpty) return button;
    return Tooltip(message: tooltip, child: button);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;

    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        ValueListenableBuilder<bool>(
          valueListenable: handler.shuffleOn,
          builder: (_, shuf, _) => _ghostTransportBtn(
            context,
            tooltip: tr('Вперемешку'),
            icon: Icons.shuffle_rounded,
            iconSize: 19,
            boxSize: 36,
            color: shuf
                ? cs.primary
                : cs.onSurfaceVariant.withValues(alpha: 0.72),
            dot: shuf,
            onTap: () {
              tick();
              handler.toggleShuffle();
            },
          ),
        ),
        const SizedBox(width: 10),
        _ghostTransportBtn(
          context,
          icon: Icons.skip_previous_rounded,
          iconSize: 28,
          boxSize: 40,
          color: cs.onSurface,
          onTap: () {
            tick();
            handler.skipToPrevious();
          },
        ),
        const SizedBox(width: 14),
        DesktopTapScale(
          pressedScale: 0.90,
          hoverScale: 1.04,
          child: Material(
            color: cs.onSurface,
            shape: const CircleBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              customBorder: const CircleBorder(),
              onTap: () {
                tick();
                if (playing) {
                  handler.pause();
                } else {
                  handler.play();
                }
              },
              child: SizedBox.square(
                dimension: 46,
                child: Center(
                  child: Icon(
                    playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                    size: 26,
                    color: cs.surface,
                  ),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 14),
        _ghostTransportBtn(
          context,
          icon: Icons.skip_next_rounded,
          iconSize: 28,
          boxSize: 40,
          color: cs.onSurface,
          onTap: () {
            tick();
            handler.skipToNext();
          },
        ),
        const SizedBox(width: 10),
        StreamBuilder<LoopMode>(
          stream: handler.player.loopModeStream,
          initialData: handler.player.loopMode,
          builder: (_, snap) {
            final mode = snap.data ?? handler.player.loopMode;
            final isOne = mode == LoopMode.one || handler.loopOn(track);
            final isAll = !isOne && mode == LoopMode.all;
            final active = isOne || isAll;
            return _ghostTransportBtn(
              context,
              tooltip: isOne
                  ? tr('Повтор трека')
                  : (isAll ? tr('Повтор очереди') : tr('Повтор')),
              icon: isOne ? Icons.repeat_one_rounded : Icons.repeat_rounded,
              iconSize: 19,
              boxSize: 36,
              color: active
                  ? cs.primary
                  : cs.onSurfaceVariant.withValues(alpha: 0.72),
              dot: active,
              onTap: () {
                tick();
                unawaited(handler.cycleRepeat());
              },
            );
          },
        ),
      ],
    );
  }
}

class _TonalActionCircle extends StatefulWidget {
  const _TonalActionCircle({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.active = false,
  });

  final String tooltip;
  final IconData icon;
  final VoidCallback onPressed;
  final bool active;

  @override
  State<_TonalActionCircle> createState() => _TonalActionCircleState();
}

class _TonalActionCircleState extends State<_TonalActionCircle> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final bg = _hovered
        ? (widget.active
            ? cs.primary.withValues(alpha: 0.14)
            : cs.onSurface.withValues(alpha: 0.08))
        : Colors.transparent;
    final fg = widget.active ? cs.primary : cs.onSurfaceVariant;

    return Tooltip(
      message: widget.tooltip,
      child: DesktopTapScale(
        pressedScale: 0.90,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: Material(
            color: bg,
            shape: const CircleBorder(),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              customBorder: const CircleBorder(),
              hoverColor: Colors.transparent,
              onTap: widget.onPressed,
              child: SizedBox.square(
                dimension: 34,
                child: Center(
                  child: Icon(
                    widget.icon,
                    size: 19,
                    color: fg,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CoverFavoriteAction extends StatefulWidget {
  const _CoverFavoriteAction({required this.track});

  final Track track;

  @override
  State<_CoverFavoriteAction> createState() => _CoverFavoriteActionState();
}

class _CoverFavoriteActionState extends State<_CoverFavoriteAction> {
  bool _liked = false;

  @override
  void initState() {
    super.initState();
    favoritesVersion.addListener(_load);
    _load();
  }

  @override
  void didUpdateWidget(covariant _CoverFavoriteAction oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.track.source != widget.track.source ||
        oldWidget.track.id != widget.track.id) {
      _load();
    }
  }

  @override
  void dispose() {
    favoritesVersion.removeListener(_load);
    super.dispose();
  }

  Future<void> _load() async {
    final t = widget.track;
    try {
      final v = await isFavorite(
        source: t.source,
        id: t.id,
      );
      if (mounted &&
          widget.track.source == t.source &&
          widget.track.id == t.id &&
          v != _liked) {
        setState(() => _liked = v);
      }
    } catch (_) {}
  }

  Future<void> _toggle() async {
    tick();
    final t = widget.track;
    final want = !_liked;
    setState(() => _liked = want);
    try {
      final res = await toggleTrackFavoriteWithWave(t);
      favoritesVersion.value++;
      if (res) {
        unawaited(OfflineManager.instance.onTrackAddedToFavorites(t));
      }
      if (mounted &&
          widget.track.source == t.source &&
          widget.track.id == t.id &&
          res != want) {
        setState(() => _liked = res);
      }
    } catch (_) {
      if (mounted &&
          widget.track.source == t.source &&
          widget.track.id == t.id) {
        setState(() => _liked = !want);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return _TonalActionCircle(
      tooltip: _liked ? tr('Убрать из любимого') : tr('В любимые'),
      icon: _liked ? Icons.favorite_rounded : Icons.favorite_border_rounded,
      active: _liked,
      onPressed: () => unawaited(_toggle()),
    );
  }
}

class _ClickableAlbumTitleLink extends StatefulWidget {
  const _ClickableAlbumTitleLink({
    required this.title,
    required this.fontSize,
    required this.onTap,
  });

  final String title;
  final double fontSize;
  final VoidCallback onTap;

  @override
  State<_ClickableAlbumTitleLink> createState() =>
      _ClickableAlbumTitleLinkState();
}

class _ClickableAlbumTitleLinkState extends State<_ClickableAlbumTitleLink> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Text(
          widget.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: widget.fontSize,
            height: 1.15,
            fontWeight: FontWeight.w800,
            letterSpacing: -0.45,
            color: cs.onSurface,
            decoration:
                _hovered ? TextDecoration.underline : TextDecoration.none,
            decorationColor: cs.onSurface,
          ),
        ),
      ),
    );
  }
}

class _ClickableArtistLink extends StatefulWidget {
  const _ClickableArtistLink({
    required this.artist,
    required this.onTap,
  });

  final String artist;
  final VoidCallback onTap;

  @override
  State<_ClickableArtistLink> createState() => _ClickableArtistLinkState();
}

class _ClickableArtistLinkState extends State<_ClickableArtistLink> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Text(
          widget.artist,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 14.5,
            fontWeight: FontWeight.w500,
            color: _hovered
                ? cs.onSurface
                : cs.onSurfaceVariant.withValues(alpha: 0.85),
            decoration:
                _hovered ? TextDecoration.underline : TextDecoration.none,
          ),
        ),
      ),
    );
  }
}

class _PlayerScrubSection extends StatefulWidget {
  const _PlayerScrubSection({
    super.key,
    required this.handler,
    required this.track,
    required this.snippetData,
  });

  final PolyAudioHandler handler;
  final Track track;
  final Snippet? snippetData;

  @override
  State<_PlayerScrubSection> createState() => _PlayerScrubSectionState();
}

class _PlayerScrubSectionState extends State<_PlayerScrubSection> {
  double? _dragFrac;
  double? _pendingSeekFrac;
  DateTime? _pendingSeekUntil;
  bool _hovered = false;
  late Stream<Duration> _positionStream;
  late final Listenable _windowVisibilityListenable = Listenable.merge([
    WinPlatformService.instance.hiddenToTray,
    WinPlatformService.instance.windowMinimized,
  ]);

  void _initPositionStream() {
    _positionStream = widget.handler.player.positionStream
        .where((_) => WinPlatformService.instance.isWindowVisible)
        .distinct((a, b) {
          final step = WinPlatformService.instance.scrubDistinctStepMs(
            reducedMotion: isReducedMotion,
            interactive: _hovered || _dragFrac != null,
            activeMs: 200,
          );
          return (a.inMilliseconds ~/ step) == (b.inMilliseconds ~/ step);
        });
  }

  void _onVisibilityChanged() {
    if (!mounted || !WinPlatformService.instance.isWindowVisible) return;
    _initPositionStream();
    setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _initPositionStream();
    _windowVisibilityListenable.addListener(_onVisibilityChanged);
  }

  @override
  void didUpdateWidget(covariant _PlayerScrubSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.handler, widget.handler)) {
      _initPositionStream();
    }
    if (oldWidget.track.source != widget.track.source ||
        oldWidget.track.id != widget.track.id) {
      _dragFrac = null;
      _pendingSeekFrac = null;
      _pendingSeekUntil = null;
    }
  }

  @override
  void dispose() {
    _windowVisibilityListenable.removeListener(_onVisibilityChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return StreamBuilder<Duration?>(
      stream: widget.handler.player.durationStream,
      initialData: widget.handler.player.duration,
      builder: (context, durSnap) => StreamBuilder<Duration>(
        stream: _positionStream,
        initialData: widget.handler.player.position,
        builder: (context, posSnap) {
          final dur = durSnap.data ??
              (widget.track.durationSec > 0
                  ? Duration(
                      milliseconds: (widget.track.durationSec * 1000).round(),
                    )
                  : Duration.zero);
          final pos = posSnap.data ?? Duration.zero;
          final totalMs = dur.inMilliseconds;
          final curFrac = totalMs > 0
              ? (pos.inMilliseconds / totalMs).clamp(0.0, 1.0)
              : 0.0;
          double? activePendingFrac;
          if (_pendingSeekFrac != null && _pendingSeekUntil != null) {
            if (DateTime.now().isBefore(_pendingSeekUntil!)) {
              final targetMs = (totalMs * _pendingSeekFrac!).round();
              if (totalMs > 0 && (pos.inMilliseconds - targetMs).abs() <= 600) {
                _pendingSeekFrac = null;
                _pendingSeekUntil = null;
              } else {
                activePendingFrac = _pendingSeekFrac;
              }
            } else {
              _pendingSeekFrac = null;
              _pendingSeekUntil = null;
            }
          }
          final frac = _dragFrac ?? activePendingFrac ?? curFrac;
          final shownPos = totalMs > 0
              ? Duration(milliseconds: (totalMs * frac).round())
              : pos;

          final totalSec = totalMs / 1000.0;
          final sn = widget.snippetData;
          final hasBest = totalMs > 0 &&
              sn != null &&
              totalSec > 0 &&
              sn.endSec > sn.startSec;
          final bestStart =
              hasBest ? (sn.startSec / totalSec).clamp(0.0, 1.0) : 0.0;
          final bestEnd =
              hasBest ? (sn.endSec / totalSec).clamp(0.0, 1.0) : 0.0;
          final expanded = _hovered || _dragFrac != null;
          final railHeight = expanded ? 5.5 : 3.5;

          return RepaintBoundary(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                MouseRegion(
                  cursor: totalMs > 0
                      ? SystemMouseCursors.click
                      : SystemMouseCursors.basic,
                  onEnter: (_) => setState(() => _hovered = true),
                  onExit: (_) => setState(() => _hovered = false),
                  child: LayoutBuilder(
                    builder: (context, box) {
                      final w = math.max(1.0, box.maxWidth);
                      double calcFrac(double dx) => (dx / w).clamp(0.0, 1.0);
                      void commitSeek(double f) {
                        if (totalMs <= 0) return;
                        _pendingSeekFrac = f;
                        _pendingSeekUntil = DateTime.now()
                            .add(const Duration(milliseconds: 1200));
                        widget.handler.seek(
                          Duration(milliseconds: (totalMs * f).round()),
                        );
                      }

                      return GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTapUp: totalMs > 0
                            ? (d) {
                                final f = calcFrac(d.localPosition.dx);
                                setState(() {
                                  _dragFrac = null;
                                  commitSeek(f);
                                });
                              }
                            : null,
                        onHorizontalDragStart: totalMs > 0
                            ? (d) => setState(
                                  () => _dragFrac = calcFrac(d.localPosition.dx),
                                )
                            : null,
                        onHorizontalDragUpdate: totalMs > 0
                            ? (d) => setState(
                                  () => _dragFrac = calcFrac(d.localPosition.dx),
                                )
                            : null,
                        onHorizontalDragEnd: totalMs > 0
                            ? (_) {
                                final f = _dragFrac;
                                setState(() {
                                  _dragFrac = null;
                                  if (f != null) commitSeek(f);
                                });
                              }
                            : null,
                        onHorizontalDragCancel: () =>
                            setState(() => _dragFrac = null),
                        child: SizedBox(
                          height: 18,
                          width: w,
                          child: CustomPaint(
                            painter: DesktopScrubRailPainter(
                              progress: frac,
                              railHeight: railHeight,
                              trackColor: cs.onSurface.withValues(alpha: 0.14),
                              fillColor: cs.primary,
                              hasSnippet: hasBest && bestEnd > bestStart,
                              snippetStart: bestStart,
                              snippetEnd: bestEnd,
                              snippetColor: Color.lerp(
                                    cs.primary,
                                    cs.secondaryContainer,
                                    0.48,
                                  ) ??
                                  cs.primary,
                              minSnippetWidth: 6.0,
                              thumbRadius: (totalMs > 0 && expanded) ? 5.5 : 0.0,
                              thumbColor: cs.primary,
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                ),
                const SizedBox(height: 3),
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      _fmtDur(shownPos),
                      style: TextStyle(
                        fontSize: 11.5,
                        color: cs.onSurfaceVariant.withValues(alpha: 0.72),
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    if (sn != null)
                      Tooltip(
                        message:
                            '${tr('Лучший момент')} · ${_fmtSec(sn.startSec)}',
                        child: InkWell(
                          borderRadius: BorderRadius.circular(999),
                          onTap: () {
                            tick();
                            widget.handler.seek(
                              Duration(
                                milliseconds: (sn.startSec * 1000).round(),
                              ),
                            );
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.graphic_eq_rounded,
                                  size: 13,
                                  color: cs.primary,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  _fmtSec(sn.startSec),
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w600,
                                    color: cs.onSurfaceVariant.withValues(
                                      alpha: 0.84,
                                    ),
                                    fontFeatures: const [
                                      FontFeature.tabularFigures(),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    Text(
                      _fmtDur(dur),
                      style: TextStyle(
                        fontSize: 11.5,
                        color: cs.onSurfaceVariant.withValues(alpha: 0.72),
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}
