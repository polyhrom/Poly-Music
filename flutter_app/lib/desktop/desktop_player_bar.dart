import 'dart:async';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart' show LoopMode;

import '../album_page.dart' show openAlbum;
import '../ambient_pulse.dart' show AmbientPulse;
import '../anim_settings.dart'
    show
        ProgressBarCompanion,
        animQuality,
        isAnimationsOff,
        isReducedMotion,
        progressBarCompanion,
        setProgressBarCompanion;
import '../app_gradient.dart' show appGradient;
import '../art.dart' show artImage;
import '../artist_page.dart' show shareTrack, showTrackMenu;
import '../audio.dart' show PolyAudioHandler;
import '../i18n.dart' show tr;
import '../main.dart' show audio;
import '../marquee.dart' show Marquee;
import '../player_extras.dart' show favoritesVersion;
import '../settings_page.dart' show tick;
import '../smart_wave.dart'
    show markTrackNotInterested, smartWave, toggleTrackFavoriteWithWave;
import '../src/rust/api/core.dart' show Snippet, Track, snippet;
import '../src/rust/api/library.dart' show isFavorite;
import '../src/rust/api/win_audio.dart'
    show winAudioListDevices, winAudioSetDevice;
import '../together.dart' show Together, showTogetherSheet;
import 'desktop_dialogs.dart';
import 'desktop_motion.dart'
    show DesktopSmoothScrollWrapper, DesktopTapScale;
import 'desktop_progress_bar.dart';
import 'desktop_theme_tokens.dart';
import 'poly_connect.dart' show PolyConnectService, RemotePlaybackSession;
import 'win_platform_service.dart';

PolyAudioHandler? _safeAudio() {
  try {
    return audio;
  } catch (_) {
    return null;
  }
}

/// Bottom 80px Yandex-Music-style Desktop Player Dock:
/// - `80px` height, `12px` radius, `1px` subtle translucent white border
/// - Adaptive track cover HSL background (`L = 20%`, fallback `#141414` / `#999999`)
/// - Always-visible full-height Background Split Fill (`rgba(255, 255, 255, 0.051)`)
/// - Top-edge interactive yellow scrubber (`#FED42B`) revealing smoothly on `±6px`
///   bar hover (`150ms`), or optional permanent audio-reactive companion skins
///   (Car with 0.65s reverse, Duck bounce, Nyan 6-stripe wave rainbow, Cosmic)
/// - Floating timecode pills (`44×18`, `r=9`) and clamped cursor seek tooltip (`50×22`, `r=11`)
/// - Expanded top hit-zone, instant local scrub preview, and single seek commit on release.
class DesktopPlayerBar extends StatefulWidget {
  const DesktopPlayerBar({
    super.key,
    required this.nav,
    this.onOpenTogether,
    this.topHeadroom = 0.0,
    this.bottomHeadroom = 0.0,
  });

  /// Vertical headroom reserved above the 80px bar inside [DesktopShell] so
  /// floating timecode pills (`-24/-36px`), hover tooltip, companion sprites,
  /// and expanded top hit-zone (`-6/-22px`) paint & hit-test without blocking panes.
  static const double defaultTopHeadroom = 44.0;

  /// Vertical headroom below the 80px bar inside [DesktopShell] for the `±6px`
  /// expanded vertical bar hover trigger.
  static const double defaultBottomHeadroom = 6.0;

  final DesktopNavController nav;
  final VoidCallback? onOpenTogether;
  final double topHeadroom;
  final double bottomHeadroom;

  @override
  State<DesktopPlayerBar> createState() => _DesktopPlayerBarState();
}

class _DesktopPlayerBarState extends State<DesktopPlayerBar>
    with SingleTickerProviderStateMixin {
  static const String _defaultDeviceValue = '__poly_default_audio_device__';
  static final Map<String, Snippet?> _snippetCache = <String, Snippet?>{};

  final ValueNotifier<double> _idleVol = ValueNotifier<double>(1.0);
  final ValueNotifier<bool> _idleMuted = ValueNotifier<bool>(false);

  late final AnimationController _hoverCtrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 150),
    reverseDuration: const Duration(milliseconds: 150),
  );

  List<String> _audioDevices = const [];
  String? _selectedDevice;
  bool _handoffBusy = false;
  bool _startingWave = false;

  // Adaptive cover HSL(h, s%, 20%) state
  String? _colorArtUrl;
  Color? _adaptiveBgColor;

  // Snippet highlight state
  String? _snippetKey;
  Snippet? _snippet;

  // Hover & Scrub UX state
  bool _barHovered = false;
  bool _scrubHovered = false;
  double? _scrubHoverX;
  int? _activePointerId;
  double? _scrubFrac;
  double _scrubOriginFrac = 0.0;
  double? _lastScrubFrac;

  // Companion audio-reactivity & reversing state
  bool _playingNow = false;
  bool _reversing = false;
  Timer? _reverseTimer;
  double _animTimeSec = 0.0;
  double _bass = 0.0;
  double _energy = 0.0;
  bool _pulseSubscribed = false;

  bool get _isLinux =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.linux;

  bool get _isDesktopAudio =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux);

  String get _outputDeviceLabel => _isLinux
      ? tr('Устройство вывода (ALSA / PipeWire)')
      : tr('Устройство вывода (WASAPI)');

  @override
  void initState() {
    super.initState();
    progressBarCompanion.addListener(_onCompanionChanged);
    animQuality.addListener(_onMotionSettingChanged);
    DesktopPlayerBarBus.rewindSeq.addListener(_onExternalRewind);
    if (_isDesktopAudio) {
      unawaited(_refreshAudioDevices());
    }
  }

  @override
  void dispose() {
    _unsubscribePulse();
    _reverseTimer?.cancel();
    progressBarCompanion.removeListener(_onCompanionChanged);
    animQuality.removeListener(_onMotionSettingChanged);
    DesktopPlayerBarBus.rewindSeq.removeListener(_onExternalRewind);
    _hoverCtrl.dispose();
    _idleVol.dispose();
    _idleMuted.dispose();
    super.dispose();
  }

  void _onCompanionChanged() {
    if (!mounted) return;
    _reconcilePulse();
    setState(() {});
  }

  void _onMotionSettingChanged() {
    if (!mounted) return;
    _syncHoverTarget();
    _reconcilePulse();
  }

  void _onExternalRewind() {
    if (!mounted) return;
    if (progressBarCompanion.value == ProgressBarCompanion.car) {
      _triggerReversing();
    }
  }

  void _triggerReversing() {
    _reverseTimer?.cancel();
    final wasReversing = _reversing;
    _reversing = true;
    _reverseTimer = Timer(const Duration(milliseconds: 650), () {
      if (!mounted) return;
      setState(() => _reversing = false);
      _reconcilePulse();
    });
    _reconcilePulse();
    if (!wasReversing && mounted) {
      setState(() {});
    }
  }

  void _cancelReversing() {
    if (!_reversing) return;
    _reverseTimer?.cancel();
    _reverseTimer = null;
    setState(() => _reversing = false);
    _reconcilePulse();
  }

  void _reconcilePulse() {
    final comp = progressBarCompanion.value;
    final needPulse =
        comp != ProgressBarCompanion.none &&
        !isAnimationsOff &&
        (_playingNow || _reversing || _bass > 0.005 || _energy > 0.005);
    if (needPulse) {
      if (!_pulseSubscribed) {
        _pulseSubscribed = true;
        AmbientPulse.instance.subscribe(_onCompanionPulse, highRate: true);
      }
    } else {
      if (_bass != 0.0 || _energy != 0.0) {
        _bass = 0.0;
        _energy = 0.0;
      }
      _unsubscribePulse();
    }
  }

  void _unsubscribePulse() {
    if (!_pulseSubscribed) return;
    _pulseSubscribed = false;
    AmbientPulse.instance.unsubscribe(_onCompanionPulse);
  }

  void _onCompanionPulse() {
    if (!mounted) {
      _unsubscribePulse();
      return;
    }
    final dt = AmbientPulse.instance.lastDtSec.clamp(0.004, 0.08);
    if (_playingNow || _reversing) {
      _animTimeSec += dt;
    }
    final sample = sampleProgressAudioEnergy(
      playing: _playingNow,
      timeSec: _animTimeSec,
    );
    final smooth = (dt * (_playingNow ? 14.0 : 9.0)).clamp(0.08, 1.0);
    _bass += (sample.bass - _bass) * smooth;
    _energy += (sample.energy - _energy) * smooth;

    if (!_playingNow && !_reversing && _bass < 0.005 && _energy < 0.005) {
      _bass = 0.0;
      _energy = 0.0;
      _unsubscribePulse();
    }
    setState(() {});
  }

  void _syncHoverTarget() {
    final wantHover = _barHovered || _scrubHovered || _scrubFrac != null;
    if (isAnimationsOff) {
      _hoverCtrl.value = wantHover ? 1.0 : 0.0;
      return;
    }
    if (wantHover) {
      if (_hoverCtrl.status != AnimationStatus.forward &&
          _hoverCtrl.value < 1.0) {
        _hoverCtrl.forward();
      }
    } else {
      if (_hoverCtrl.status != AnimationStatus.reverse &&
          _hoverCtrl.value > 0.0) {
        _hoverCtrl.reverse();
      }
    }
  }

  void _setBarHovered(bool hovered) {
    if (_barHovered == hovered) return;
    _barHovered = hovered;
    _syncHoverTarget();
  }

  void _syncAdaptiveArt(String? artUrl) {
    final normalized = (artUrl != null && artUrl.isNotEmpty) ? artUrl : null;
    if (normalized == _colorArtUrl) return;
    _colorArtUrl = normalized;
    if (normalized == null) {
      _adaptiveBgColor = null;
      return;
    }
    final cached = peekAdaptiveBarColor(normalized);
    _adaptiveBgColor = cached;
    if (cached != null) return;
    final requested = normalized;
    unawaited(
      resolveAdaptiveBarColor(requested).then((resolved) {
        if (!mounted || _colorArtUrl != requested) return;
        if (resolved != _adaptiveBgColor) {
          setState(() => _adaptiveBgColor = resolved);
        }
      }),
    );
  }

  void _syncSnippet(PolyAudioHandler? handler, Track? track) {
    if (handler == null || track == null || track.durationSec <= 0) {
      if (_snippetKey != null) {
        _snippetKey = null;
        _snippet = null;
      }
      return;
    }
    final key = '${track.source}:${track.id}';
    if (_snippetKey == key) return;
    _snippetKey = key;
    if (_snippetCache.containsKey(key)) {
      _snippet = _snippetCache[key];
      return;
    }
    _snippet = null;
    unawaited(_fetchSnippet(key, track));
  }

  Future<void> _fetchSnippet(String key, Track track) async {
    try {
      final res = await snippet(
        source: track.source,
        id: track.id,
        durationSec: track.durationSec,
      );
      if (_snippetCache.length > 64) {
        _snippetCache.remove(_snippetCache.keys.first);
      }
      _snippetCache[key] = res;
      if (mounted && _snippetKey == key) {
        setState(() => _snippet = res);
      }
    } catch (_) {
      _snippetCache[key] = null;
    }
  }

  Future<void> _refreshAudioDevices() async {
    if (!_isDesktopAudio) return;
    try {
      final list = await winAudioListDevices();
      if (mounted) {
        setState(() => _audioDevices = list);
      }
    } catch (_) {}
  }

  Future<void> _selectAudioDevice(String value) async {
    tick();
    final String? name = value == _defaultDeviceValue ? null : value;
    try {
      await winAudioSetDevice(name: name);
      if (mounted) {
        setState(() => _selectedDevice = name);
      }
    } catch (_) {}
  }

  Future<void> _startIdleWave() async {
    final handler = _safeAudio();
    if (_startingWave || handler == null) return;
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

  Future<void> _takeOverRemote() async {
    if (_handoffBusy) return;
    tick();
    setState(() => _handoffBusy = true);
    try {
      await PolyConnectService.instance.takeOverHere();
    } catch (_) {
    } finally {
      if (mounted) setState(() => _handoffBusy = false);
    }
  }

  Future<void> _showProgressStyleDialog() async {
    final options = <(ProgressBarCompanion, String, String, IconData)>[
      (
        ProgressBarCompanion.none,
        tr('Стандартный'),
        tr('Адаптивный ползунок в цвет темы и мягкая фоновая заливка'),
        Icons.linear_scale_rounded,
      ),
      (
        ProgressBarCompanion.car,
        tr('Машинка'),
        tr('Красный след, фары, выхлоп и задний ход при перемотке'),
        Icons.directions_car_rounded,
      ),
      (
        ProgressBarCompanion.duck,
        tr('Уточка'),
        tr('Прыгает в такт басу и пульсирует под ритм'),
        Icons.cruelty_free_rounded,
      ),
      (
        ProgressBarCompanion.nyan,
        tr('Nyan-режим'),
        tr('6-полосная волнистая пиксельная радуга'),
        Icons.auto_awesome_rounded,
      ),
      (
        ProgressBarCompanion.cosmic,
        tr('Космос'),
        tr('Градиент #9B84EC → #52B6FF, звёздная пыль и свечение'),
        Icons.rocket_launch_rounded,
      ),
    ];

    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return Theme(
          data: desktopSolidDialogTheme(ctx),
          child: ValueListenableBuilder<ProgressBarCompanion>(
            valueListenable: progressBarCompanion,
            builder: (ctx, current, _) => Dialog(
              backgroundColor: DesktopTokens.dialogSurface(ctx),
              surfaceTintColor: Colors.transparent,
              shape: DesktopTokens.dialogShape(ctx, radius: 24),
              clipBehavior: Clip.antiAlias,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Icon(
                            Icons.auto_awesome_motion_rounded,
                            size: 22,
                            color: cs.primary,
                          ),
                          const SizedBox(width: 10),
                          Expanded(
                            child: Text(
                              tr('Стиль прогресс-бара'),
                              style: const TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w800,
                              ),
                            ),
                          ),
                          IconButton(
                            onPressed: () => Navigator.of(ctx).pop(),
                            icon: const Icon(Icons.close_rounded, size: 19),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      for (final (mode, title, sub, icon) in options)
                        ListTile(
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(14),
                          ),
                          selected: current == mode,
                          selectedTileColor: cs.primary.withValues(alpha: 0.14),
                          leading: Icon(
                            icon,
                            color: current == mode
                                ? cs.primary
                                : cs.onSurfaceVariant,
                          ),
                          title: Text(
                            title,
                            style: const TextStyle(fontWeight: FontWeight.w700),
                          ),
                          subtitle: Text(
                            sub,
                            style: TextStyle(
                              fontSize: 12,
                              color: cs.onSurfaceVariant,
                            ),
                          ),
                          trailing: current == mode
                              ? Icon(
                                  Icons.check_circle_rounded,
                                  color: cs.primary,
                                  size: 20,
                                )
                              : null,
                          onTap: () {
                            tick();
                            unawaited(setProgressBarCompanion(mode));
                            Navigator.of(ctx).pop();
                          },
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
  }

  @override
  Widget build(BuildContext context) {
    final handler = _safeAudio();
    final totalHeight =
        widget.topHeadroom + DesktopTokens.barHeight + widget.bottomHeadroom;

    return SizedBox(
      height: totalHeight,
      child: handler == null
          ? _buildInteractiveShell(
              context,
              handler: null,
              track: null,
              media: null,
              playbackState: null,
              pos: Duration.zero,
              dur: Duration.zero,
            )
          : StreamBuilder<MediaItem?>(
              stream: handler.mediaItem,
              initialData: handler.mediaItem.valueOrNull,
              builder: (context, mSnap) => StreamBuilder<PlaybackState>(
                stream: handler.playbackState.distinct(
                  (a, b) =>
                      a.playing == b.playing &&
                      a.processingState == b.processingState &&
                      a.queueIndex == b.queueIndex,
                ),
                initialData: handler.playbackState.valueOrNull,
                builder: (context, pbSnap) => StreamBuilder<Duration?>(
                  stream: handler.player.durationStream,
                  initialData: handler.player.duration,
                  builder: (context, durSnap) => StreamBuilder<Duration>(
                    stream: handler.player.positionStream
                        .where((_) => WinPlatformService.instance.isWindowVisible)
                        .distinct((a, b) {
                          final step =
                              WinPlatformService.instance.scrubDistinctStepMs(
                                reducedMotion: isReducedMotion,
                                interactive:
                                    _barHovered ||
                                    _scrubHovered ||
                                    _scrubFrac != null,
                                activeMs: 120,
                              );
                          return (a.inMilliseconds ~/ step) ==
                              (b.inMilliseconds ~/ step);
                        }),
                    initialData: handler.player.position,
                    builder: (context, posSnap) {
                      final track = handler.current;
                      final media = mSnap.data;
                      final pb = pbSnap.data;
                      final dur =
                          durSnap.data ??
                          (track != null && track.durationSec > 0
                              ? Duration(
                                  milliseconds: (track.durationSec * 1000)
                                      .round(),
                                )
                              : Duration.zero);
                      final pos = posSnap.data ?? Duration.zero;
                      return _buildInteractiveShell(
                        context,
                        handler: handler,
                        track: track,
                        media: media,
                        playbackState: pb,
                        pos: pos,
                        dur: dur,
                      );
                    },
                  ),
                ),
              ),
            ),
    );
  }

  Widget _buildInteractiveShell(
    BuildContext context, {
    required PolyAudioHandler? handler,
    required Track? track,
    required MediaItem? media,
    required PlaybackState? playbackState,
    required Duration pos,
    required Duration dur,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final brightness = theme.brightness;
    final artUrl = media?.artUri?.toString() ?? track?.artwork;
    _syncSnippet(handler, track);

    final playing = playbackState?.playing ?? handler?.player.playing ?? false;
    if (_playingNow != playing) {
      _playingNow = playing;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _reconcilePulse();
      });
    }

    final totalMs = dur.inMilliseconds;
    final canSeek = handler != null && track != null && totalMs > 0;
    final liveFrac =
        totalMs > 0 ? (pos.inMilliseconds / totalMs).clamp(0.0, 1.0) : 0.0;
    final displayProgress = _scrubFrac ?? liveFrac;
    final displayTime = totalMs > 0
        ? Duration(milliseconds: (totalMs * displayProgress).round())
        : Duration.zero;

    final totalSec = totalMs / 1000.0;
    final sn = _snippet;
    final hasBest =
        canSeek && sn != null && totalSec > 0 && sn.endSec > sn.startSec;
    final bestStart = hasBest ? (sn.startSec / totalSec).clamp(0.0, 1.0) : 0.0;
    final bestEnd = hasBest ? (sn.endSec / totalSec).clamp(0.0, 1.0) : 0.0;

    final barTop = widget.topHeadroom;
    final companion = progressBarCompanion.value;
    final hasCompanion = companion != ProgressBarCompanion.none;

    final hoverBandTop = math.max(0.0, barTop - 6.0);
    final hoverPadTop = barTop - hoverBandTop;

    final hitAbove = hasCompanion ? 22.0 : 6.0;
    final scrubHitTop = math.max(0.0, barTop - hitAbove);
    final scrubHitBottom = barTop + 12.0;
    final scrubHitHeight = math.max(12.0, scrubHitBottom - scrubHitTop);

    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.nav,
        appGradient,
        DesktopTokens.activeBackdropColor,
      ]),
      builder: (context, _) {
        final grad = appGradient.value;
        final glass = DesktopTokens.isGlass(grad);
        final vivid = DesktopTokens.isVividGlass(grad);
        final useTrackCoverBg = grad.mode == 'track' && track != null;
        _syncAdaptiveArt(useTrackCoverBg ? artUrl : null);

        final Color targetBg;
        final Border barBorder;
        if (brightness == Brightness.light) {
          targetBg = useTrackCoverBg
              ? (_adaptiveBgColor ?? fallbackAdaptiveBarColor(brightness))
              : fallbackAdaptiveBarColor(brightness);
          barBorder = Border.all(
            color: Colors.white.withValues(alpha: 0.20),
            width: 1.0,
          );
        } else if (useTrackCoverBg) {
          final baseTrackBg =
              _adaptiveBgColor ?? DesktopTokens.barSurface(context, glass: glass);
          targetBg = glass
              ? baseTrackBg.withValues(alpha: vivid ? 0.44 : 0.68)
              : baseTrackBg;
          barBorder = Border.all(
            color: Colors.white.withValues(alpha: vivid ? 0.13 : 0.09),
            width: 1.0,
          );
        } else {
          targetBg = DesktopTokens.barSurface(context, glass: glass);
          barBorder =
              DesktopTokens.panelBorder(context, glass: glass) ??
              Border.all(
                color: Colors.white.withValues(alpha: 0.08),
                width: 1.0,
              );
        }

        final splitFillColor =
            (Color.lerp(Colors.white, cs.primary, 0.26) ?? Colors.white)
                .withValues(
                  alpha: brightness == Brightness.dark
                      ? (vivid ? 0.062 : (glass ? 0.048 : 0.036))
                      : 0.08,
                );

        final hideOverlay =
            widget.nav.fullscreenPlayer ||
            widget.nav.tab == DesktopNavTab.player;
        return LayoutBuilder(
      builder: (context, constraints) {
        final barWidth = math.max(1.0, constraints.maxWidth);
        final trackWidth = math.max(1.0, barWidth - 16.0);

        double calcFrac(double localX) =>
            ((localX - 8.0) / trackWidth).clamp(0.0, 1.0);

        Duration? scrubHoverTime;
        if (canSeek && _scrubHoverX != null) {
          final hf = calcFrac(_scrubHoverX!);
          scrubHoverTime = Duration(milliseconds: (totalMs * hf).round());
        }

        void commitSeek(double frac) {
          if (!canSeek || totalMs <= 0) return;
          final targetMs = (totalMs * frac).round().clamp(0, totalMs);
          handler.seek(Duration(milliseconds: targetMs));
        }

        return Stack(
          clipBehavior: Clip.none,
          children: [
            // 1. Expanded ±6px vertical hover container holding the 80px bar
            Positioned(
              left: 0,
              right: 0,
              top: hoverBandTop,
              bottom: 0,
              child: MouseRegion(
                opaque: false,
                onEnter: (_) => _setBarHovered(true),
                onExit: (_) => _setBarHovered(false),
                child: Padding(
                  padding: EdgeInsets.only(
                    top: hoverPadTop,
                    bottom: widget.bottomHeadroom,
                  ),
                  child: AnimatedContainer(
                    key: const ValueKey('desktop_player_bar_container'),
                    duration: isAnimationsOff
                        ? Duration.zero
                        : const Duration(milliseconds: 300),
                    curve: Curves.easeOutCubic,
                    height: DesktopTokens.barHeight,
                    decoration: BoxDecoration(
                      color: targetBg,
                      borderRadius: BorderRadius.circular(
                        DesktopTokens.barRadius,
                      ),
                    ),
                    foregroundDecoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(
                        DesktopTokens.barRadius,
                      ),
                      border: barBorder,
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(
                        DesktopTokens.barRadius,
                      ),
                      child: Stack(
                        fit: StackFit.expand,
                        children: [
                          // Always-visible subtle Background Split Fill
                          Positioned.fill(
                            child: IgnorePointer(
                              child: CustomPaint(
                                key: const ValueKey(
                                  'desktop_player_bg_split_fill',
                                ),
                                painter: DesktopBarBackgroundFillPainter(
                                  progress: displayProgress,
                                  radius: DesktopTokens.barRadius,
                                  fillColor: splitFillColor,
                                ),
                              ),
                            ),
                          ),
                          Material(
                            color: Colors.transparent,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 18,
                              ),
                              child: _buildBarRow(
                                context,
                                handler: handler,
                                track: track,
                                media: media,
                                playbackState: playbackState,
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

            // 2. Top scrubber & companion visual layer (hidden in fullscreen)
            if (!hideOverlay)
              Positioned.fill(
                child: IgnorePointer(
                  child: AnimatedBuilder(
                    animation: _hoverCtrl,
                    builder: (context, _) {
                      final hoverT = Curves.easeOutCubic.transform(
                        _hoverCtrl.value,
                      );
                      return CustomPaint(
                        key: const ValueKey('desktop_top_progress_paint'),
                        painter: DesktopTopProgressPainter(
                          progress: displayProgress,
                          hoverT: hoverT,
                          barTop: barTop,
                          companion: companion,
                          accentColor: cs.primary,
                          bass: _bass,
                          energy: _energy,
                          animTimeSec: _animTimeSec,
                          playing: playing,
                          reversing: _reversing,
                          hasSnippet: hasBest,
                          snippetStart: bestStart,
                          snippetEnd: bestEnd,
                        ),
                      );
                    },
                  ),
                ),
              ),

            // 3. Expanded interactive scrub hit-zone above/along top edge
            if (!hideOverlay)
              Positioned(
                left: 0,
                right: 0,
                top: scrubHitTop,
                height: scrubHitHeight,
                child: MouseRegion(
                  key: const ValueKey('desktop_progress_scrub_zone'),
                  cursor: canSeek
                      ? SystemMouseCursors.click
                      : SystemMouseCursors.basic,
                  onEnter: (e) {
                    _scrubHovered = true;
                    _scrubHoverX = e.localPosition.dx;
                    _syncHoverTarget();
                    setState(() {});
                  },
                  onHover: (e) {
                    final nextX = e.localPosition.dx;
                    if (_scrubHoverX == null ||
                        (nextX - _scrubHoverX!).abs() >= 0.5) {
                      setState(() => _scrubHoverX = nextX);
                    }
                  },
                  onExit: (_) {
                    _scrubHovered = false;
                    if (_activePointerId == null) {
                      _scrubHoverX = null;
                    }
                    _syncHoverTarget();
                    setState(() {});
                  },
                  child: Listener(
                    behavior: HitTestBehavior.opaque,
                    onPointerDown: (event) {
                      if (!canSeek ||
                          (event.buttons & kPrimaryMouseButton) == 0 &&
                              event.kind == PointerDeviceKind.mouse) {
                        return;
                      }
                      final f = calcFrac(event.localPosition.dx);
                      _activePointerId = event.pointer;
                      _scrubOriginFrac = liveFrac;
                      _lastScrubFrac = f;
                      _scrubHoverX = event.localPosition.dx;
                      setState(() => _scrubFrac = f);
                      _syncHoverTarget();
                    },
                    onPointerMove: (event) {
                      if (_activePointerId != event.pointer || !canSeek) return;
                      final f = calcFrac(event.localPosition.dx);
                      final prev = _lastScrubFrac ?? f;
                      _lastScrubFrac = f;
                      _scrubHoverX = event.localPosition.dx;
                      if (companion == ProgressBarCompanion.car) {
                        if (f < prev - 0.0005) {
                          _triggerReversing();
                        } else if (f > prev + 0.003) {
                          _cancelReversing();
                        }
                      }
                      setState(() => _scrubFrac = f);
                    },
                    onPointerUp: (event) {
                      if (_activePointerId != event.pointer) return;
                      final f = _scrubFrac ?? calcFrac(event.localPosition.dx);
                      final movedLeft = f < _scrubOriginFrac - 0.004;
                      _activePointerId = null;
                      _lastScrubFrac = null;
                      if (!_scrubHovered) {
                        _scrubHoverX = null;
                      }
                      setState(() => _scrubFrac = null);
                      _syncHoverTarget();
                      if (canSeek) {
                        if (companion == ProgressBarCompanion.car &&
                            movedLeft) {
                          _triggerReversing();
                        }
                        commitSeek(f);
                      }
                    },
                    onPointerCancel: (event) {
                      if (_activePointerId != event.pointer) return;
                      _activePointerId = null;
                      _lastScrubFrac = null;
                      if (!_scrubHovered) {
                        _scrubHoverX = null;
                      }
                      setState(() => _scrubFrac = null);
                      _syncHoverTarget();
                    },
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onHorizontalDragStart: (_) {},
                      onTapDown: (_) {},
                      child: const SizedBox.expand(),
                    ),
                  ),
                ),
              ),

            // 4. Floating timecode pills & clamped hover tooltip (IgnorePointer)
            if (!hideOverlay)
              Positioned.fill(
                child: AnimatedBuilder(
                  animation: _hoverCtrl,
                  builder: (context, _) {
                    final hoverT = Curves.easeOutCubic.transform(
                      _hoverCtrl.value,
                    );
                    return DesktopProgressTimecodeOverlay(
                      barWidth: barWidth,
                      barTop: barTop,
                      hoverT: hoverT,
                      hasCompanion: hasCompanion,
                      currentTime: displayTime,
                      totalDuration: dur,
                      canSeek: canSeek,
                      scrubHoverX: (_scrubHovered || _scrubFrac != null)
                          ? _scrubHoverX
                          : null,
                      scrubHoverTime: (_scrubHovered || _scrubFrac != null)
                          ? scrubHoverTime
                          : null,
                    );
                  },
                ),
              ),
          ],
        );
      },
    );
      },
    );
  }

  Widget _buildBarRow(
    BuildContext context, {
    required PolyAudioHandler? handler,
    required Track? track,
    required MediaItem? media,
    required PlaybackState? playbackState,
  }) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          flex: 10,
          child: _buildLeftNowPlaying(context, handler, track, media),
        ),
        const SizedBox(width: 12),
        Expanded(
          flex: 14,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 620),
              child: _buildCenterTransport(
                context,
                handler,
                track,
                playbackState,
              ),
            ),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          flex: 11,
          child: Align(
            alignment: Alignment.centerRight,
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: _buildRightTools(context, handler),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildLeftNowPlaying(
    BuildContext context,
    PolyAudioHandler? handler,
    Track? track,
    MediaItem? media,
  ) {
    final cs = Theme.of(context).colorScheme;
    final artUrl = media?.artUri?.toString() ?? track?.artwork;
    final title = track?.title ?? media?.title ?? tr('Ничего не играет');
    final artist = track?.artist ?? media?.artist ?? '';
    final hasTrack = track != null;

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            onTap: () {
              tick();
              if (hasTrack) {
                widget.nav.toggleExpandedPlayer();
              } else {
                unawaited(_startIdleWave());
              }
            },
            onSecondaryTapDown:
                hasTrack ? (_) => showTrackMenu(context, track) : null,
            child: Hero(
              tag: 'desktop_bar_cover',
              child: Container(
                width: 52,
                height: 52,
                decoration: BoxDecoration(
                  color: cs.surfaceContainerHigh,
                  borderRadius: BorderRadius.circular(10),
                ),
                clipBehavior: Clip.antiAlias,
                child: artUrl != null && artUrl.isNotEmpty
                    ? artImage(artUrl, size: 52)
                    : Center(
                        child: _startingWave
                            ? const SizedBox.square(
                                dimension: 20,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : Icon(
                                Icons.music_note_rounded,
                                size: 22,
                                color: cs.onSurfaceVariant,
                              ),
                      ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 12),
        Flexible(
          fit: FlexFit.loose,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _BarTitleLink(
                title: title,
                hasTrack: hasTrack,
                onTap: () {
                  tick();
                  if (hasTrack) {
                    openAlbum(context, track, nav: widget.nav);
                  } else {
                    unawaited(_startIdleWave());
                  }
                },
              ),
              if (artist.trim().isNotEmpty) ...[
                const SizedBox(height: 2),
                MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    onTap: track == null || track.artist.trim().isEmpty
                        ? null
                        : () {
                            tick();
                            widget.nav.openArtistView(
                              track.artist,
                              source: track.source,
                            );
                          },
                    child: Text(
                      artist,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12.5,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
        if (hasTrack) ...[
          const SizedBox(width: 10),
          Container(
            key: const ValueKey('desktop_player_track_actions'),
            padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 2),
            decoration: BoxDecoration(
              color: Colors.white.withValues(alpha: 0.055),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _BarFavoriteButton(track: track),
                _BarIconButton(
                  tooltip: tr('Не интересно'),
                  icon: Icons.block_rounded,
                  size: 30,
                  iconSize: 17,
                  onPressed: handler == null
                      ? null
                      : () async {
                          tick();
                          await markTrackNotInterested(track);
                          if (handler.tracks.length > 1) {
                            unawaited(handler.skipToNext());
                          } else {
                            unawaited(handler.stop());
                          }
                        },
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildCenterTransport(
    BuildContext context,
    PolyAudioHandler? handler,
    Track? track,
    PlaybackState? playbackState,
  ) {
    final playing = playbackState?.playing ?? handler?.player.playing ?? false;
    final loading =
        playbackState?.processingState == AudioProcessingState.loading ||
        playbackState?.processingState == AudioProcessingState.buffering;
    final hasTrack = track != null && handler != null;

    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (handler != null)
          ValueListenableBuilder<bool>(
            valueListenable: handler.shuffleOn,
            builder: (context, shuf, _) => _BarIconButton(
              tooltip: tr('Вперемешку'),
              icon: Icons.shuffle_rounded,
              active: shuf,
              onPressed: () {
                tick();
                handler.toggleShuffle();
              },
            ),
          )
        else
          _BarIconButton(
            tooltip: tr('Вперемешку'),
            icon: Icons.shuffle_rounded,
            onPressed: null,
          ),
        const SizedBox(width: 6),
        _BarIconButton(
          tooltip: tr('Предыдущий'),
          icon: Icons.skip_previous_rounded,
          iconSize: 25,
          onPressed: hasTrack
              ? () {
                  tick();
                  handler.skipToPrevious();
                }
              : null,
        ),
        const SizedBox(width: 10),
        _BarPlayButton(
          playing: playing,
          loading: loading && !playing,
          onPressed: () {
            tick();
            if (!hasTrack) {
              unawaited(_startIdleWave());
              return;
            }
            playing ? handler.pause() : handler.play();
          },
        ),
        const SizedBox(width: 10),
        _BarIconButton(
          tooltip: tr('Следующий'),
          icon: Icons.skip_next_rounded,
          iconSize: 25,
          onPressed: hasTrack
              ? () {
                  tick();
                  handler.skipToNext();
                }
              : null,
        ),
        const SizedBox(width: 6),
        _buildRepeatIconButton(context, handler, track),
      ],
    );
  }

  Widget _buildRepeatIconButton(
    BuildContext context,
    PolyAudioHandler? handler,
    Track? track,
  ) {
    if (handler == null) {
      return _BarIconButton(
        tooltip: tr('Повтор'),
        icon: Icons.repeat_rounded,
        onPressed: null,
      );
    }
    return StreamBuilder<LoopMode>(
      stream: handler.player.loopModeStream,
      initialData: handler.player.loopMode,
      builder: (context, snap) {
        final mode = snap.data ?? handler.player.loopMode;
        final isOne =
            mode == LoopMode.one || (track != null && handler.loopOn(track));
        final isAll = !isOne && mode == LoopMode.all;
        final active = isOne || isAll;
        return _BarIconButton(
          tooltip: isOne
              ? tr('Повтор трека')
              : (isAll ? tr('Повтор очереди') : tr('Повтор')),
          icon: isOne ? Icons.repeat_one_rounded : Icons.repeat_rounded,
          active: active,
          onPressed: () {
            tick();
            unawaited(handler.cycleRepeat());
          },
        );
      },
    );
  }

  Future<void> _startTrackWave(Track track) async {
    final handler = _safeAudio();
    if (handler == null) return;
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

  Future<void> _showWasapiDialog() async {
    await _refreshAudioDevices();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final cs = Theme.of(ctx).colorScheme;
        return Theme(
          data: desktopSolidDialogTheme(ctx),
          child: Dialog(
            backgroundColor: DesktopTokens.dialogSurface(ctx),
            surfaceTintColor: Colors.transparent,
            shape: DesktopTokens.dialogShape(ctx, radius: 24),
            clipBehavior: Clip.antiAlias,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 420, maxHeight: 460),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 18, 20, 16),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        Icon(
                          Icons.speaker_group_rounded,
                          size: 22,
                          color: cs.primary,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            _outputDeviceLabel,
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: tr('Обновить'),
                          onPressed: () async {
                            await _refreshAudioDevices();
                            if (ctx.mounted) (ctx as Element).markNeedsBuild();
                          },
                          icon: const Icon(Icons.refresh_rounded, size: 19),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    Flexible(
                      child: ListView(
                        shrinkWrap: true,
                        children: [
                          ListTile(
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14),
                            ),
                            selected: _selectedDevice == null,
                            leading: Icon(
                              _selectedDevice == null
                                  ? Icons.check_circle_rounded
                                  : Icons.speaker_rounded,
                              color: _selectedDevice == null
                                  ? cs.primary
                                  : cs.onSurfaceVariant,
                            ),
                            title: Text(tr('Системное по умолчанию')),
                            onTap: () {
                              Navigator.of(ctx).pop();
                              unawaited(
                                _selectAudioDevice(_defaultDeviceValue),
                              );
                            },
                          ),
                          for (final dev in _audioDevices)
                            ListTile(
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(14),
                              ),
                              selected: _selectedDevice == dev,
                              leading: Icon(
                                _selectedDevice == dev
                                    ? Icons.check_circle_rounded
                                    : Icons.headphones_rounded,
                                color: _selectedDevice == dev
                                    ? cs.primary
                                    : cs.onSurfaceVariant,
                              ),
                              title: Text(
                                dev,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                              ),
                              onTap: () {
                                Navigator.of(ctx).pop();
                                unawaited(_selectAudioDevice(dev));
                              },
                            ),
                        ],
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

  Widget _buildRightTools(BuildContext context, PolyAudioHandler? handler) {
    final cs = Theme.of(context).colorScheme;
    final track = handler?.current;
    final sleepActive =
        handler != null &&
        (handler.sleepAt != null || handler.sleepAfterTracks != null);

    return ListenableBuilder(
      listenable: widget.nav,
      builder: (context, _) {
        final expanded =
            widget.nav.fullscreenPlayer || widget.nav.tab == DesktopNavTab.player;
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (PolyConnectService.enabled)
              ValueListenableBuilder<RemotePlaybackSession?>(
                valueListenable: PolyConnectService.instance.remoteSession,
                builder: (context, session, _) {
                  return AnimatedSize(
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeOutCubic,
                    child: session == null
                        ? const SizedBox.shrink()
                        : Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: _PolyConnectHandoffPill(
                              session: session,
                              busy: _handoffBusy,
                              onTap: _takeOverRemote,
                            ),
                          ),
                  );
                },
              ),
            if (widget.nav.rightSideEnabled) ...[
              _BarIconButton(
                tooltip: tr('Текст песни'),
                icon: Icons.lyrics_rounded,
                active:
                    !expanded && widget.nav.sideMode == DesktopSideMode.lyrics,
                onPressed: () {
                  tick();
                  if (expanded) {
                    widget.nav.setFullscreenPlayer(false);
                    widget.nav.setSideMode(DesktopSideMode.lyrics);
                  } else {
                    widget.nav.toggleSide(DesktopSideMode.lyrics);
                  }
                },
              ),
              _BarIconButton(
                tooltip: tr('Очередь'),
                icon: Icons.queue_music_rounded,
                active:
                    !expanded && widget.nav.sideMode == DesktopSideMode.queue,
                onPressed: () {
                  tick();
                  if (expanded) {
                    widget.nav.setFullscreenPlayer(false);
                    widget.nav.setSideMode(DesktopSideMode.queue);
                  } else {
                    widget.nav.toggleSide(DesktopSideMode.queue);
                  }
                },
              ),
            ],
            _BarTogetherButton(
              onPressed: () {
                tick();
                final cb = widget.onOpenTogether;
                if (cb != null) {
                  cb();
                } else {
                  showTogetherSheet(context);
                }
              },
            ),
            _buildVolumeControl(context, handler, cs),
            _BarIconButton(
              tooltip: expanded ? tr('Свернуть') : tr('Развернуть'),
              icon: expanded
                  ? Icons.close_fullscreen_rounded
                  : Icons.open_in_full_rounded,
              active: expanded,
              onPressed: () {
                tick();
                widget.nav.toggleExpandedPlayer();
              },
            ),
            _buildMoreMenuButton(
              context,
              handler: handler,
              track: track,
              cs: cs,
              sleepActive: sleepActive,
            ),
          ],
        );
      },
    );
  }

  Widget _buildMoreMenuButton(
    BuildContext context, {
    required PolyAudioHandler? handler,
    required Track? track,
    required ColorScheme cs,
    required bool sleepActive,
  }) {
    final comp = progressBarCompanion.value;
    final compLabel = switch (comp) {
      ProgressBarCompanion.none => tr('Стандарт'),
      ProgressBarCompanion.car => tr('Машинка'),
      ProgressBarCompanion.duck => tr('Уточка'),
      ProgressBarCompanion.nyan => 'Nyan',
      ProgressBarCompanion.cosmic => tr('Космос'),
    };
    return PopupMenuButton<String>(
      tooltip: tr('Ещё'),
      padding: EdgeInsets.zero,
      shape: DesktopTokens.menuShape(context),
      color: DesktopTokens.menuSurface(context),
      surfaceTintColor: Colors.transparent,
      elevation: 12,
      shadowColor: Colors.black.withValues(alpha: 0.60),
      offset: Offset(0, track != null ? -396 : -220),
      icon: Icon(Icons.more_horiz_rounded, size: 20, color: cs.onSurfaceVariant),
      onSelected: (action) {
        tick();
        switch (action) {
          case 'wave':
            if (track != null) unawaited(_startTrackWave(track));
          case 'playlist':
            if (track != null) {
              unawaited(showDesktopAddToPlaylistDialog(context, [track]));
            }
          case 'artist':
            if (track != null && track.artist.trim().isNotEmpty) {
              widget.nav.openArtistView(track.artist, source: track.source);
            }
          case 'share':
            if (track != null) shareTrack(track);
          case 'track_menu':
            if (track != null) showTrackMenu(context, track);
          case 'progress_style':
            unawaited(_showProgressStyleDialog());
          case 'sleep':
            if (handler != null) {
              unawaited(
                showDesktopSleepDialog(context).then((_) {
                  if (mounted) setState(() {});
                }),
              );
            }
          case 'eq':
            if (handler != null) {
              unawaited(showDesktopEqualizerDialog(context));
            }
          case 'wasapi':
            unawaited(_showWasapiDialog());
        }
      },
      itemBuilder: (ctx) => [
        if (track != null) ...[
          PopupMenuItem<String>(
            value: 'wave',
            child: Row(
              children: [
                const Icon(Icons.waves_rounded, size: 18),
                const SizedBox(width: 10),
                Text(tr('Волна по треку')),
              ],
            ),
          ),
          PopupMenuItem<String>(
            value: 'playlist',
            child: Row(
              children: [
                const Icon(Icons.playlist_add_rounded, size: 18),
                const SizedBox(width: 10),
                Text(tr('Добавить в плейлист')),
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
                  Text(tr('Исполнитель')),
                ],
              ),
            ),
          PopupMenuItem<String>(
            value: 'share',
            child: Row(
              children: [
                const Icon(Icons.share_rounded, size: 18),
                const SizedBox(width: 10),
                Text(tr('Поделиться')),
              ],
            ),
          ),
          PopupMenuItem<String>(
            value: 'track_menu',
            child: Row(
              children: [
                const Icon(Icons.tune_rounded, size: 18),
                const SizedBox(width: 10),
                Text(tr('Все действия с треком…')),
              ],
            ),
          ),
          const PopupMenuDivider(),
        ],
        PopupMenuItem<String>(
          value: 'progress_style',
          child: Row(
            children: [
              Icon(
                Icons.auto_awesome_motion_rounded,
                size: 18,
                color: comp != ProgressBarCompanion.none ? cs.primary : null,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(tr('Стиль прогресс-бара')),
                    Text(
                      compLabel,
                      style: TextStyle(
                        fontSize: 11,
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        PopupMenuItem<String>(
          value: 'sleep',
          enabled: handler != null,
          child: Row(
            children: [
              Icon(
                Icons.bedtime_rounded,
                size: 18,
                color: sleepActive ? cs.primary : null,
              ),
              const SizedBox(width: 10),
              Expanded(child: Text(tr('Таймер сна'))),
              if (sleepActive)
                Container(
                  width: 8,
                  height: 8,
                  decoration: BoxDecoration(
                    color: cs.primary,
                    shape: BoxShape.circle,
                  ),
                ),
            ],
          ),
        ),
        PopupMenuItem<String>(
          value: 'eq',
          enabled: handler != null,
          child: Row(
            children: [
              const Icon(Icons.equalizer_rounded, size: 18),
              const SizedBox(width: 10),
              Text(tr('Эквалайзер')),
            ],
          ),
        ),
        if (_isDesktopAudio)
          PopupMenuItem<String>(
            value: 'wasapi',
            child: Row(
              children: [
                Icon(
                  _selectedDevice != null
                      ? Icons.headphones_rounded
                      : Icons.speaker_group_rounded,
                  size: 18,
                  color: _selectedDevice != null ? cs.primary : null,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(_outputDeviceLabel),
                      if (_selectedDevice != null)
                        Text(
                          _selectedDevice!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: cs.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildVolumeControl(
    BuildContext context,
    PolyAudioHandler? handler,
    ColorScheme cs,
  ) {
    final volListenable = handler?.masterVolume ?? _idleVol;
    final muteListenable = handler?.muted ?? _idleMuted;

    return ListenableBuilder(
      listenable: Listenable.merge([volListenable, muteListenable]),
      builder: (context, _) {
        final eff =
            muteListenable.value ? 0.0 : volListenable.value.clamp(0.0, 1.0);
        final IconData volIcon;
        if (eff <= 0.001) {
          volIcon = Icons.volume_off_rounded;
        } else if (eff < 0.48) {
          volIcon = Icons.volume_down_rounded;
        } else {
          volIcon = Icons.volume_up_rounded;
        }

        return Listener(
          behavior: HitTestBehavior.translucent,
          onPointerSignal: (event) {
            if (event is PointerScrollEvent &&
                !DesktopSmoothScrollWrapper.isSyntheticEvent(event)) {
              final step = event.scrollDelta.dy != 0
                  ? (-event.scrollDelta.dy.sign * 0.05)
                  : (event.scrollDelta.dx.sign * 0.05);
              if (step != 0) {
                final next = (eff + step).clamp(0.0, 1.0);
                if (handler != null) {
                  unawaited(handler.setMasterVolume(next));
                } else {
                  _idleVol.value = next;
                  _idleMuted.value = next <= 0.001;
                }
              }
            }
          },
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              _BarIconButton(
                tooltip: eff <= 0.001 ? tr('Включить звук') : tr('Без звука'),
                icon: volIcon,
                size: 32,
                iconSize: 19,
                onPressed: () {
                  tick();
                  if (handler != null) {
                    unawaited(handler.toggleMute());
                  } else {
                    _idleMuted.value = !_idleMuted.value;
                  }
                },
              ),
              SizedBox(
                width: 84,
                child: SliderTheme(
                  data: SliderTheme.of(context).copyWith(
                    trackHeight: 4,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 5.5,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 11,
                    ),
                    activeTrackColor: cs.primary,
                    inactiveTrackColor: cs.surfaceContainerHighest,
                    thumbColor: cs.primary,
                  ),
                  child: Slider(
                    value: eff,
                    onChanged: (v) {
                      if (handler != null) {
                        unawaited(handler.setMasterVolume(v));
                      } else {
                        _idleVol.value = v;
                        _idleMuted.value = v <= 0.001;
                      }
                    },
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _PolyConnectHandoffPill extends StatelessWidget {
  const _PolyConnectHandoffPill({
    required this.session,
    required this.busy,
    required this.onTap,
  });

  final RemotePlaybackSession session;
  final bool busy;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final sub = session.track.artist.trim().isNotEmpty
        ? '${session.track.artist} — ${session.track.title}'
        : session.track.title;
    return Tooltip(
      message: '${tr('Продолжить с')} ${session.deviceName}: $sub',
      child: Material(
        color: cs.secondaryContainer,
        borderRadius: BorderRadius.circular(999),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: busy ? null : onTap,
          borderRadius: BorderRadius.circular(999),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 168),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (busy)
                    SizedBox.square(
                      dimension: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: cs.onSecondaryContainer,
                      ),
                    )
                  else
                    Icon(
                      Icons.devices_rounded,
                      size: 15,
                      color: cs.onSecondaryContainer,
                    ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      '${tr('Продолжить с')} ${session.deviceName}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                        color: cs.onSecondaryContainer,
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
  }
}

class _BarFavoriteButton extends StatefulWidget {
  const _BarFavoriteButton({required this.track});

  final Track track;

  @override
  State<_BarFavoriteButton> createState() => _BarFavoriteButtonState();
}

class _BarFavoriteButtonState extends State<_BarFavoriteButton> {
  bool _liked = false;

  @override
  void initState() {
    super.initState();
    favoritesVersion.addListener(_load);
    _load();
  }

  @override
  void didUpdateWidget(covariant _BarFavoriteButton oldWidget) {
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
    try {
      final v = await isFavorite(
        source: widget.track.source,
        id: widget.track.id,
      );
      if (mounted && v != _liked) setState(() => _liked = v);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return IconButton(
      tooltip: _liked ? tr('Убрать из любимого') : tr('В любимые'),
      style: IconButton.styleFrom(
        minimumSize: const Size.square(30),
        fixedSize: const Size.square(30),
        padding: EdgeInsets.zero,
      ),
      onPressed: () async {
        tick();
        final want = !_liked;
        setState(() => _liked = want);
        try {
          final v = await toggleTrackFavoriteWithWave(widget.track);
          favoritesVersion.value++;
          if (mounted && v != want) setState(() => _liked = v);
        } catch (_) {
          if (mounted) setState(() => _liked = !want);
        }
      },
      icon: Icon(
        _liked ? Icons.favorite_rounded : Icons.favorite_border_rounded,
        size: 19,
        color: _liked ? cs.primary : cs.onSurfaceVariant,
      ),
    );
  }
}

class _BarPlayButton extends StatelessWidget {
  const _BarPlayButton({
    required this.playing,
    required this.loading,
    required this.onPressed,
  });

  final bool playing;
  final bool loading;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final radius = playing ? 14.0 : 22.0;
    return Tooltip(
      message: playing ? tr('Пауза') : tr('Играть'),
      verticalOffset: 34,
      child: DesktopTapScale(
        pressedScale: 0.92,
        hoverScale: 1.04,
        child: TweenAnimationBuilder<double>(
          tween: Tween<double>(begin: radius, end: radius),
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutBack,
          builder: (context, animRadius, child) => Material(
            color: cs.primary,
            borderRadius: BorderRadius.circular(animRadius.clamp(12.0, 22.0)),
            elevation: playing ? 4 : 0,
            shadowColor: cs.primary.withValues(alpha: 0.44),
            clipBehavior: Clip.antiAlias,
            child: child,
          ),
          child: InkWell(
            onTap: onPressed,
            child: SizedBox.square(
              dimension: 44,
              child: Center(
                child: loading
                    ? SizedBox.square(
                        dimension: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.2,
                          color: cs.onPrimary,
                        ),
                      )
                    : Icon(
                        playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                        size: 26,
                        color: cs.onPrimary,
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _BarIconButton extends StatelessWidget {
  const _BarIconButton({
    required this.tooltip,
    required this.icon,
    this.active = false,
    this.size = 34,
    this.iconSize = 19,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final bool active;
  final double size;
  final double iconSize;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return DesktopTapScale(
      pressedScale: 0.92,
      enabled: onPressed != null,
      child: IconButton(
        tooltip: tooltip,
        style: IconButton.styleFrom(
          minimumSize: Size.square(size),
          fixedSize: Size.square(size),
          padding: EdgeInsets.zero,
          backgroundColor: active
              ? cs.onSurface.withValues(alpha: 0.09)
              : Colors.transparent,
          hoverColor: cs.onSurface.withValues(alpha: 0.11),
        ),
        onPressed: onPressed,
        icon: Icon(
          icon,
          size: iconSize,
          color: onPressed == null
              ? cs.onSurfaceVariant.withValues(alpha: 0.38)
              : (active ? cs.primary : cs.onSurfaceVariant),
        ),
      ),
    );
  }
}

class _BarTogetherButton extends StatelessWidget {
  const _BarTogetherButton({required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return ListenableBuilder(
      listenable: Listenable.merge([
        Together.instance.room,
        Together.instance.unreadChat,
      ]),
      builder: (context, _) {
        final inRoom = Together.instance.active;
        final unread = Together.instance.unreadChat.value;
        return Stack(
          clipBehavior: Clip.none,
          children: [
            _BarIconButton(
              tooltip: tr('Слушать вместе'),
              icon: Icons.groups_rounded,
              active: inRoom,
              onPressed: onPressed,
            ),
            if (inRoom || unread > 0)
              Positioned(
                right: 3,
                top: 3,
                child: IgnorePointer(
                  child: Container(
                    constraints: const BoxConstraints(
                      minWidth: 14,
                      minHeight: 14,
                    ),
                    padding: EdgeInsets.symmetric(
                      horizontal: unread > 0 ? 4 : 0,
                    ),
                    decoration: BoxDecoration(
                      color: unread > 0 ? cs.error : cs.primary,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    alignment: Alignment.center,
                    child: unread > 0
                        ? Text(
                            unread > 9 ? '9+' : '$unread',
                            style: TextStyle(
                              fontSize: 9.5,
                              fontWeight: FontWeight.w800,
                              color: cs.onError,
                              height: 1.0,
                            ),
                          )
                        : null,
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _BarTitleLink extends StatefulWidget {
  const _BarTitleLink({
    required this.title,
    required this.hasTrack,
    required this.onTap,
  });

  final String title;
  final bool hasTrack;
  final VoidCallback onTap;

  @override
  State<_BarTitleLink> createState() => _BarTitleLinkState();
}

class _BarTitleLinkState extends State<_BarTitleLink> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final showLinkHover = widget.hasTrack && _hovered;
    final content = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Marquee(
          widget.title,
          style: TextStyle(
            fontSize: 14,
            fontWeight: FontWeight.w700,
            color: widget.hasTrack ? cs.onSurface : cs.onSurfaceVariant,
            decoration:
                showLinkHover ? TextDecoration.underline : TextDecoration.none,
            decorationColor: cs.onSurface,
          ),
        ),
      ),
    );
    if (!widget.hasTrack) return content;
    return Tooltip(
      message: tr('Открыть альбом'),
      child: content,
    );
  }
}
