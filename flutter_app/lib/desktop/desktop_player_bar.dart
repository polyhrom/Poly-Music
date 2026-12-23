import 'dart:async';
import 'dart:math' as math;

import 'package:audio_service/audio_service.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import '../poly_liquid_loader.dart' show PolyLiquidLoader;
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
import '../api.dart' show Api;
import '../app_gradient.dart' show appGradient;
import '../art.dart' show artImage;
import '../artist_page.dart' show shareTrack, showTrackMenu;
import '../audio.dart' show PolyAudioHandler;
import '../i18n.dart' show tr;
import '../lava_glass.dart';
import '../main.dart' show audio;
import '../marquee.dart' show Marquee;
import '../offline_manager.dart' show OfflineManager;
import '../player_extras.dart' show favoritesVersion;
import '../poly_minimal_icons.dart' show PolyIconKind, PolyMinimalIcon;
import '../settings_page.dart' show tick;
import '../smart_wave.dart'
    show markTrackNotInterested, smartWave, toggleTrackFavoriteWithWave;
import '../src/rust/api/core.dart' show Snippet, Track, snippet;
import '../src/rust/api/library.dart' show isFavorite;
import '../src/rust/api/win_audio.dart'
    show winAudioListDevices, winAudioSetDevice;
import '../theme.dart'
    show
        isDualAccentPreset,
        isFlowDarkPreset,
        isFlowLightPreset,
        isLavaGlassPreset,
        themeAccent,
        themePreset;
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
    this.flush = false,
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
  final bool flush;

  @override
  State<DesktopPlayerBar> createState() => _DesktopPlayerBarState();
}

class _DesktopPlayerBarState extends State<DesktopPlayerBar>
    with SingleTickerProviderStateMixin {
  static const String _defaultDeviceValue = '__poly_default_audio_device__';
  static final Map<String, Snippet?> _snippetCache = <String, Snippet?>{};

  final ValueNotifier<double> _idleVol = ValueNotifier<double>(1.0);
  final ValueNotifier<bool> _idleMuted = ValueNotifier<bool>(false);
  final ValueNotifier<double> _displayProgress = ValueNotifier<double>(0.0);
  final ValueNotifier<DesktopProgressFrame> _progressFrame =
      ValueNotifier<DesktopProgressFrame>(const DesktopProgressFrame());
  final ValueNotifier<_ScrubOverlayState> _overlayState =
      ValueNotifier<_ScrubOverlayState>(const _ScrubOverlayState());

  late final AnimationController _hoverCtrl = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 150),
    reverseDuration: const Duration(milliseconds: 150),
  );
  late final Listenable _topProgressRepaint = Listenable.merge([
    _progressFrame,
    _hoverCtrl,
  ]);

  // Cached audio streams & subscriptions (avoid recreating streams in build())
  PolyAudioHandler? _boundHandler;
  Stream<PlaybackState>? _playbackStateStream;
  StreamSubscription<Duration>? _positionSub;
  StreamSubscription<Duration?>? _durationSub;
  StreamSubscription<MediaItem?>? _mediaSub;
  Duration _livePos = Duration.zero;
  Duration? _liveDur;
  int _lastPosBucket = -1;
  int _lastPosStep = 0;
  int _lastBuildDurMs = 0;
  bool _lastBuildCanSeek = false;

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
  Duration? _pendingSeekPos;
  DateTime? _pendingSeekUntil;
  late final Listenable _windowVisibilityListenable = Listenable.merge([
    WinPlatformService.instance.hiddenToTray,
    WinPlatformService.instance.windowMinimized,
  ]);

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
    _windowVisibilityListenable.addListener(_onWindowVisibilityChanged);
    _bindHandler(_safeAudio());
    if (_isDesktopAudio) {
      unawaited(_refreshAudioDevices());
    }
  }

  void _onWindowVisibilityChanged() {
    if (!mounted || !WinPlatformService.instance.isWindowVisible) return;
    _livePos = _boundHandler?.player.position ?? _livePos;
    _liveDur = _boundHandler?.player.duration ?? _liveDur;
    _lastPosBucket = -1;
    _syncProgressNotifiers();
  }

  @override
  void didUpdateWidget(covariant DesktopPlayerBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final handler = _safeAudio();
    if (!identical(handler, _boundHandler)) {
      _bindHandler(handler);
    }
  }

  @override
  void dispose() {
    _positionSub?.cancel();
    _durationSub?.cancel();
    _mediaSub?.cancel();
    _unsubscribePulse();
    _reverseTimer?.cancel();
    progressBarCompanion.removeListener(_onCompanionChanged);
    animQuality.removeListener(_onMotionSettingChanged);
    DesktopPlayerBarBus.rewindSeq.removeListener(_onExternalRewind);
    _windowVisibilityListenable.removeListener(_onWindowVisibilityChanged);
    _hoverCtrl.dispose();
    _displayProgress.dispose();
    _progressFrame.dispose();
    _overlayState.dispose();
    _idleVol.dispose();
    _idleMuted.dispose();
    super.dispose();
  }

  void _bindHandler(PolyAudioHandler? handler, {bool fromBuild = false}) {
    if (identical(handler, _boundHandler) &&
        (handler == null || _playbackStateStream != null)) {
      return;
    }
    _positionSub?.cancel();
    _durationSub?.cancel();
    _mediaSub?.cancel();
    _positionSub = null;
    _durationSub = null;
    _mediaSub = null;
    _boundHandler = handler;
    _lastPosBucket = -1;
    _lastPosStep = 0;

    if (handler == null) {
      _playbackStateStream = null;
      _livePos = Duration.zero;
      _liveDur = null;
    } else {
      _playbackStateStream = handler.playbackState.distinct(
        (a, b) =>
            a.playing == b.playing &&
            a.processingState == b.processingState &&
            a.queueIndex == b.queueIndex,
      );
      _livePos = handler.player.position;
      _liveDur = handler.player.duration;
      _positionSub = handler.player.positionStream.listen(_onPositionTick);
      _durationSub = handler.player.durationStream.listen(_onDurationChanged);
      _mediaSub = handler.mediaItem.listen(_onMediaChanged);
    }

    if (fromBuild) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncProgressNotifiers();
      });
    } else {
      _syncProgressNotifiers();
    }
  }

  Duration _effectiveDuration([PolyAudioHandler? handler, Track? track]) {
    final h = handler ?? _boundHandler;
    final d = _liveDur ?? h?.player.duration;
    if (d != null && d > Duration.zero) return d;
    final t = track ?? h?.current;
    if (t != null && t.durationSec > 0) {
      return Duration(milliseconds: (t.durationSec * 1000).round());
    }
    return Duration.zero;
  }

  void _onPositionTick(Duration pos) {
    if (!mounted) return;
    if (!WinPlatformService.instance.isWindowVisible) return;
    final pending = _pendingSeekPos;
    final until = _pendingSeekUntil;
    if (pending != null && until != null) {
      if (DateTime.now().isBefore(until)) {
        if ((pos - pending).abs() <= const Duration(milliseconds: 600)) {
          _pendingSeekPos = null;
          _pendingSeekUntil = null;
        } else {
          return;
        }
      } else {
        _pendingSeekPos = null;
        _pendingSeekUntil = null;
      }
    }
    final step = WinPlatformService.instance.scrubDistinctStepMs(
      reducedMotion: isReducedMotion,
      interactive: _barHovered || _scrubHovered || _scrubFrac != null,
      activeMs: 120,
    );
    final bucket = pos.inMilliseconds ~/ step;
    if (bucket == _lastPosBucket && step == _lastPosStep) return;
    _lastPosBucket = bucket;
    _lastPosStep = step;
    _livePos = pos;
    _syncProgressNotifiers();
  }

  void _onDurationChanged(Duration? dur) {
    if (!mounted) return;
    _liveDur = dur;
    _syncProgressNotifiers();
    final effMs = _effectiveDuration().inMilliseconds;
    final nextCanSeek =
        _boundHandler != null && _boundHandler!.current != null && effMs > 0;
    if (effMs != _lastBuildDurMs || nextCanSeek != _lastBuildCanSeek) {
      setState(() {});
    }
  }

  void _onMediaChanged(MediaItem? _) {
    if (!mounted) return;
    _activePointerId = null;
    _scrubFrac = null;
    _lastScrubFrac = null;
    _pendingSeekPos = null;
    _pendingSeekUntil = null;
    _livePos = _boundHandler?.player.position ?? Duration.zero;
    _liveDur = _boundHandler?.player.duration;
    _lastPosBucket = -1;
    _syncHoverTarget();
    _syncProgressNotifiers();
  }

  void _syncProgressNotifiers() {
    final handler = _boundHandler;
    final track = handler?.current;
    final dur = _effectiveDuration(handler, track);
    final totalMs = dur.inMilliseconds;
    final canSeek = handler != null && track != null && totalMs > 0;
    final liveFrac = totalMs > 0
        ? (_livePos.inMilliseconds / totalMs).clamp(0.0, 1.0)
        : 0.0;
    final displayProgress = _scrubFrac ?? liveFrac;
    final displayTime = totalMs > 0
        ? Duration(milliseconds: (totalMs * displayProgress).round())
        : Duration.zero;

    if ((_displayProgress.value - displayProgress).abs() > 0.0001 ||
        (_displayProgress.value == 0.0) != (displayProgress == 0.0)) {
      _displayProgress.value = displayProgress;
    }
    _progressFrame.value = DesktopProgressFrame(
      progress: displayProgress,
      bass: _bass,
      energy: _energy,
      animTimeSec: _animTimeSec,
      reversing: _reversing,
      hoverX: (_scrubHovered || _scrubFrac != null) ? _scrubHoverX : null,
    );
    final nextOverlay = _ScrubOverlayState(
      currentTime: displayTime,
      totalDuration: dur,
      canSeek: canSeek,
      scrubHoverX: (_scrubHovered || _scrubFrac != null) ? _scrubHoverX : null,
    );
    if (_overlayState.value != nextOverlay) {
      _overlayState.value = nextOverlay;
    }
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
      _reversing = false;
      _syncProgressNotifiers();
      _reconcilePulse();
    });
    _reconcilePulse();
    if (!wasReversing && mounted) {
      _syncProgressNotifiers();
    }
  }

  void _cancelReversing() {
    if (!_reversing) return;
    _reverseTimer?.cancel();
    _reverseTimer = null;
    _reversing = false;
    _syncProgressNotifiers();
    _reconcilePulse();
  }

  void _reconcilePulse() {
    final comp = progressBarCompanion.value;
    final waveActive = comp == ProgressBarCompanion.waveform &&
        _playingNow &&
        !isReducedMotion &&
        !AmbientPulse.isWidgetTest;
    final companionActive = comp != ProgressBarCompanion.none &&
        comp != ProgressBarCompanion.waveform &&
        (_playingNow || _reversing || _bass > 0.005 || _energy > 0.005);
    final needPulse = !isAnimationsOff && (waveActive || companionActive);
    if (needPulse) {
      if (!_pulseSubscribed) {
        _pulseSubscribed = true;
        AmbientPulse.instance.subscribe(_onCompanionPulse, highRate: true);
      }
    } else {
      if (_bass != 0.0 || _energy != 0.0) {
        _bass = 0.0;
        _energy = 0.0;
        _syncProgressNotifiers();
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
    _syncProgressNotifiers();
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
    final gen = Api.instance.sessionGeneration;
    setState(() => _startingWave = true);
    try {
      final list = await smartWave();
      if (!mounted || gen != Api.instance.sessionGeneration) return;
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
        tr('Полоса (по умолчанию)'),
        tr('Спектральная полоса с капсулой, мягким свечением и таймкодами'),
        Icons.linear_scale_rounded,
      ),
      (
        ProgressBarCompanion.waveform,
        tr('Волна'),
        tr('Акустические вертикальные столбики в спектральном градиенте'),
        Icons.graphic_eq_rounded,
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
    if (!identical(handler, _boundHandler)) {
      _bindHandler(handler, fromBuild: true);
    }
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
            )
          : StreamBuilder<MediaItem?>(
              stream: handler.mediaItem,
              initialData: handler.mediaItem.valueOrNull,
              builder: (context, mSnap) => StreamBuilder<PlaybackState>(
                stream: _playbackStateStream,
                initialData: handler.playbackState.valueOrNull,
                builder: (context, pbSnap) => _buildInteractiveShell(
                  context,
                  handler: handler,
                  track: handler.current,
                  media: mSnap.data,
                  playbackState: pbSnap.data,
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

    final dur = _effectiveDuration(handler, track);
    final totalMs = dur.inMilliseconds;
    final canSeek = handler != null && track != null && totalMs > 0;
    _lastBuildDurMs = totalMs;
    _lastBuildCanSeek = canSeek;

    final totalSec = totalMs / 1000.0;
    final sn = _snippet;
    final hasBest =
        canSeek && sn != null && totalSec > 0 && sn.endSec > sn.startSec;
    final bestStart = hasBest ? (sn.startSec / totalSec).clamp(0.0, 1.0) : 0.0;
    final bestEnd = hasBest ? (sn.endSec / totalSec).clamp(0.0, 1.0) : 0.0;

    final barTop = widget.topHeadroom;
    final companion = progressBarCompanion.value;
    final hasSpriteCompanion = companion != ProgressBarCompanion.none &&
        companion != ProgressBarCompanion.waveform;

    final hoverBandTop = math.max(0.0, barTop - 6.0);
    final hoverPadTop = barTop - hoverBandTop;

    final hitAbove = hasSpriteCompanion ? 22.0 : 6.0;
    final scrubHitTop = math.max(0.0, barTop - hitAbove);
    final scrubHitBottom = barTop + 12.0;
    final scrubHitHeight = math.max(12.0, scrubHitBottom - scrubHitTop);
    const activeInset = 8.0;
    final effectiveBarTop = barTop;

    return ListenableBuilder(
      listenable: Listenable.merge([
        widget.nav,
        appGradient,
        themePreset,
        themeAccent,
        DesktopTokens.activeBackdropColor,
      ]),
      builder: (context, _) {
        final lava = isLavaGlassPreset();
        final grad = appGradient.value;
        final glass = DesktopTokens.isGlass(grad);
        final vivid = DesktopTokens.isVividGlass(grad);
        final useTrackCoverBg = !lava && grad.mode == 'track' && track != null;
        _syncAdaptiveArt(useTrackCoverBg ? artUrl : null);

        final Color targetBg;
        final Border barBorder;
        if (lava) {
          targetBg = const Color(0xFF0A0B0F).withValues(alpha: 0.78);
          barBorder = Border.all(
            color: Colors.white.withValues(alpha: 0.065),
            width: 0.85,
          );
        } else if (isFlowLightPreset() &&
            brightness == Brightness.light &&
            !useTrackCoverBg) {
          targetBg = DesktopTokens.barSurface(context, glass: glass);
          barBorder = Border.all(
            color: const Color(0xFF0C0C0E).withValues(alpha: 0.11),
            width: 1.0,
          );
        } else if (isFlowDarkPreset() &&
            brightness == Brightness.dark &&
            !useTrackCoverBg) {
          targetBg = DesktopTokens.barSurface(context, glass: glass);
          barBorder = Border.all(
            color: Colors.white.withValues(alpha: 0.10),
            width: 1.0,
          );
        } else if (brightness == Brightness.light) {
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

        final dual = isDualAccentPreset();
        final splitFillColor = lava
            ? LavaGlassPalette.accentPrimary().withValues(alpha: 0.042)
            : (dual
                    ? (Color.lerp(cs.tertiary, cs.primary, 0.32) ?? cs.tertiary)
                    : (Color.lerp(Colors.white, cs.primary, 0.26) ??
                        Colors.white))
                .withValues(
                  alpha: brightness == Brightness.dark
                      ? (dual ? 0.09 : (vivid ? 0.062 : (glass ? 0.048 : 0.036)))
                      : 0.08,
                );

        final hideOverlay =
            widget.nav.fullscreenPlayer ||
            widget.nav.tab == DesktopNavTab.player;
        return LayoutBuilder(
          builder: (context, constraints) {
            final barWidth = math.max(1.0, constraints.maxWidth);
            final trackWidth = math.max(1.0, barWidth - activeInset * 2.0);

            double calcFrac(double localX) =>
                ((localX - activeInset) / trackWidth).clamp(0.0, 1.0);

            void commitSeek(double frac) {
              final effDurMs = _effectiveDuration(handler, track).inMilliseconds;
              if (handler == null || track == null || effDurMs <= 0) return;
              final targetMs = (effDurMs * frac).round().clamp(0, effDurMs);
              final target = Duration(milliseconds: targetMs);
              _livePos = target;
              _pendingSeekPos = target;
              _pendingSeekUntil =
                  DateTime.now().add(const Duration(milliseconds: 1200));
              _lastPosBucket = -1;
              _syncProgressNotifiers();
              handler.seek(target);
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
                          borderRadius: widget.flush
                              ? BorderRadius.zero
                              : BorderRadius.circular(DesktopTokens.barRadius),
                        ),
                        foregroundDecoration: BoxDecoration(
                          borderRadius: widget.flush
                              ? BorderRadius.zero
                              : BorderRadius.circular(DesktopTokens.barRadius),
                          border: widget.flush
                              ? Border(
                                  top: BorderSide(
                                    color: cs.onSurface.withValues(alpha: 0.09),
                                    width: 1.0,
                                  ),
                                )
                              : barBorder,
                        ),
                        child: ClipRRect(
                          borderRadius: widget.flush
                              ? BorderRadius.zero
                              : BorderRadius.circular(DesktopTokens.barRadius),
                          child: Stack(
                            fit: StackFit.expand,
                            children: [
                              // Always-visible subtle Background Split Fill (isolated repaint)
                              Positioned.fill(
                                child: IgnorePointer(
                                  child: RepaintBoundary(
                                    child: CustomPaint(
                                      key: const ValueKey(
                                        'desktop_player_bg_split_fill',
                                      ),
                                      painter: DesktopBarBackgroundFillPainter(
                                        progressListenable: _displayProgress,
                                        radius: widget.flush
                                            ? 0.0
                                            : DesktopTokens.barRadius,
                                        horizontalInset: activeInset,
                                        fillColor: splitFillColor,
                                      ),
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

                // 2. Top scrubber & companion visual layer (hidden in fullscreen, isolated repaint)
                if (!hideOverlay)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: RepaintBoundary(
                        child: CustomPaint(
                          key: const ValueKey('desktop_top_progress_paint'),
                          painter: DesktopTopProgressPainter(
                            frameListenable: _progressFrame,
                            hoverAnimation: _hoverCtrl,
                            repaintListenable: _topProgressRepaint,
                            barTop: effectiveBarTop,
                            horizontalInset: activeInset,
                            companion: companion,
                            accentColor: lava
                                ? LavaGlassPalette.accentPrimary()
                                : cs.primary,
                            playing: playing,
                            hasSnippet: hasBest,
                            snippetStart: bestStart,
                            snippetEnd: bestEnd,
                            isLight: Theme.of(context).brightness ==
                                Brightness.light,
                            trackSeed: track?.id.hashCode ?? 0,
                          ),
                        ),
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
                        _syncProgressNotifiers();
                      },
                      onHover: (e) {
                        final nextX = e.localPosition.dx;
                        if (_scrubHoverX == null ||
                            (nextX - _scrubHoverX!).abs() >= 0.5) {
                          _scrubHoverX = nextX;
                          _syncProgressNotifiers();
                        }
                      },
                      onExit: (_) {
                        _scrubHovered = false;
                        if (_activePointerId == null) {
                          _scrubHoverX = null;
                        }
                        _syncHoverTarget();
                        _syncProgressNotifiers();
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
                          final effMs = _effectiveDuration(
                            handler,
                            track,
                          ).inMilliseconds;
                          _activePointerId = event.pointer;
                          _scrubOriginFrac = effMs > 0
                              ? (_livePos.inMilliseconds / effMs).clamp(0.0, 1.0)
                              : 0.0;
                          _lastScrubFrac = f;
                          _scrubHoverX = event.localPosition.dx;
                          _scrubFrac = f;
                          _syncHoverTarget();
                          _syncProgressNotifiers();
                        },
                        onPointerMove: (event) {
                          if (_activePointerId != event.pointer || !canSeek) {
                            return;
                          }
                          final f = calcFrac(event.localPosition.dx);
                          final prev = _lastScrubFrac ?? f;
                          _lastScrubFrac = f;
                          _scrubHoverX = event.localPosition.dx;
                          _scrubFrac = f;
                          if (companion == ProgressBarCompanion.car) {
                            if (f < prev - 0.0005) {
                              _triggerReversing();
                            } else if (f > prev + 0.003) {
                              _cancelReversing();
                            }
                          }
                          _syncProgressNotifiers();
                        },
                        onPointerUp: (event) {
                          if (_activePointerId != event.pointer) return;
                          final f =
                              _scrubFrac ?? calcFrac(event.localPosition.dx);
                          final movedLeft = f < _scrubOriginFrac - 0.004;
                          _activePointerId = null;
                          _lastScrubFrac = null;
                          if (!_scrubHovered) {
                            _scrubHoverX = null;
                          }
                          _scrubFrac = null;
                          _syncHoverTarget();
                          _syncProgressNotifiers();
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
                          _scrubFrac = null;
                          _syncHoverTarget();
                          _syncProgressNotifiers();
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

                // 4. Floating timecode pills & clamped hover tooltip (isolated repaint)
                if (!hideOverlay)
                  Positioned.fill(
                    child: RepaintBoundary(
                      child: AnimatedBuilder(
                        animation: _hoverCtrl,
                        builder: (context, _) {
                          final hoverT = Curves.easeOutCubic.transform(
                            _hoverCtrl.value,
                          );
                          if (hoverT <= 0.01 || barWidth < 120) {
                            return const SizedBox.shrink();
                          }
                          return ValueListenableBuilder<_ScrubOverlayState>(
                            valueListenable: _overlayState,
                            builder: (context, ov, _) {
                              Duration? scrubHoverTime;
                              final ovTotalMs = ov.totalDuration.inMilliseconds;
                              if (ov.canSeek &&
                                  ov.scrubHoverX != null &&
                                  ovTotalMs > 0) {
                                final hf = calcFrac(ov.scrubHoverX!);
                                scrubHoverTime = Duration(
                                  milliseconds: (ovTotalMs * hf).round(),
                                );
                              }
                              return DesktopProgressTimecodeOverlay(
                                barWidth: barWidth,
                                barTop: barTop,
                                hoverT: hoverT,
                                hasCompanion: hasSpriteCompanion,
                                currentTime: ov.currentTime,
                                totalDuration: ov.totalDuration,
                                canSeek: ov.canSeek,
                                scrubHoverX: ov.scrubHoverX,
                                scrubHoverTime: scrubHoverTime,
                                showEdgePills: true,
                              );
                            },
                          );
                        },
                      ),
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
                                child: PolyLiquidLoader(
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
            padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
            decoration: BoxDecoration(
              color: cs.onSurface.withValues(alpha: 0.05),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _BarFavoriteButton(track: track),
                _BarIconButton(
                  tooltip: tr('Не интересно'),
                  icon: Icons.block_rounded,
                  minimalIcon: PolyIconKind.ban,
                  size: 30,
                  iconSize: 16.5,
                  onPressed: handler == null
                      ? null
                      : () async {
                          tick();
                          try {
                            await markTrackNotInterested(track);
                          } catch (_) {}
                          final cur = handler.current;
                          if (cur == null ||
                              cur.source != track.source ||
                              cur.id != track.id) {
                            return;
                          }
                          if (handler.tracks.length > 1) {
                            unawaited(handler.skipToNext().catchError((_) {}));
                          } else {
                            unawaited(handler.stop().catchError((_) {}));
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
              minimalIcon: PolyIconKind.shuffle,
              iconSize: 17.5,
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
            minimalIcon: PolyIconKind.shuffle,
            iconSize: 17.5,
            onPressed: null,
          ),
        const SizedBox(width: 6),
        _BarIconButton(
          icon: Icons.skip_previous_rounded,
          minimalIcon: PolyIconKind.prev,
          iconSize: 19,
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
          icon: Icons.skip_next_rounded,
          minimalIcon: PolyIconKind.next,
          iconSize: 19,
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
        minimalIcon: PolyIconKind.repeat,
        iconSize: 17.5,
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
          minimalIcon: isOne ? PolyIconKind.repeatOne : PolyIconKind.repeat,
          iconSize: 17.5,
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
                minimalIcon: PolyIconKind.lyrics,
                iconSize: 17.5,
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
                minimalIcon: PolyIconKind.queue,
                iconSize: 17.5,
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
              minimalIcon:
                  expanded ? PolyIconKind.collapse : PolyIconKind.expand,
              iconSize: 16.5,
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
      ProgressBarCompanion.none => tr('Полоса'),
      ProgressBarCompanion.waveform => tr('Волна'),
      ProgressBarCompanion.car => tr('Машинка'),
      ProgressBarCompanion.duck => tr('Уточка'),
      ProgressBarCompanion.nyan => 'Nyan',
      ProgressBarCompanion.cosmic => tr('Космос'),
    };

    final entries = <_PlayerMoreEntry>[
      if (track != null) ...[
        _PlayerMoreEntry.item(
          icon: Icons.sensors_rounded,
          label: tr('Волна по треку'),
          onTap: () => unawaited(_startTrackWave(track)),
        ),
        _PlayerMoreEntry.item(
          icon: Icons.playlist_add_rounded,
          label: tr('Добавить в плейлист'),
          onTap: () =>
              unawaited(showDesktopAddToPlaylistDialog(context, [track])),
        ),
        if (track.artist.trim().isNotEmpty)
          _PlayerMoreEntry.item(
            icon: Icons.person_outline_rounded,
            label: tr('Исполнитель'),
            onTap: () =>
                widget.nav.openArtistView(track.artist, source: track.source),
          ),
        _PlayerMoreEntry.item(
          icon: Icons.share_outlined,
          label: tr('Поделиться'),
          onTap: () => shareTrack(track),
        ),
        _PlayerMoreEntry.item(
          icon: Icons.tune_rounded,
          label: tr('Все действия с треком…'),
          onTap: () => showTrackMenu(context, track),
        ),
        const _PlayerMoreEntry.divider(),
      ],
      _PlayerMoreEntry.item(
        icon: Icons.linear_scale_rounded,
        label: tr('Стиль прогресс-бара'),
        trailingValue: compLabel,
        onTap: () => unawaited(_showProgressStyleDialog()),
      ),
      _PlayerMoreEntry.item(
        icon: Icons.bedtime_outlined,
        label: tr('Таймер сна'),
        enabled: handler != null,
        showDot: sleepActive,
        onTap: () {
          if (handler != null) {
            unawaited(
              showDesktopSleepDialog(context).then((_) {
                if (mounted) setState(() {});
              }),
            );
          }
        },
      ),
      _PlayerMoreEntry.item(
        icon: Icons.equalizer_rounded,
        label: tr('Эквалайзер'),
        enabled: handler != null,
        onTap: () {
          if (handler != null) {
            unawaited(showDesktopEqualizerDialog(context));
          }
        },
      ),
      if (_isDesktopAudio)
        _PlayerMoreEntry.item(
          icon: _selectedDevice != null
              ? Icons.headphones_outlined
              : Icons.speaker_group_outlined,
          label: _outputDeviceLabel,
          trailingValue: _selectedDevice,
          onTap: () => unawaited(_showWasapiDialog()),
        ),
    ];

    return _PlayerMorePopoverButton(entries: entries);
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
                minimalIcon: eff <= 0.001
                    ? PolyIconKind.volumeMuted
                    : PolyIconKind.volume,
                size: 32,
                iconSize: 17.5,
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
                    trackHeight: 2.5,
                    thumbShape: const RoundSliderThumbShape(
                      enabledThumbRadius: 4.5,
                    ),
                    overlayShape: const RoundSliderOverlayShape(
                      overlayRadius: 10,
                    ),
                    activeTrackColor: cs.onSurface,
                    inactiveTrackColor: cs.onSurface.withValues(alpha: 0.14),
                    thumbColor: cs.onSurface,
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

@immutable
class _ScrubOverlayState {
  const _ScrubOverlayState({
    this.currentTime = Duration.zero,
    this.totalDuration = Duration.zero,
    this.canSeek = false,
    this.scrubHoverX,
  });

  final Duration currentTime;
  final Duration totalDuration;
  final bool canSeek;
  final double? scrubHoverX;

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    if (other is! _ScrubOverlayState) return false;
    if (currentTime.inSeconds != other.currentTime.inSeconds ||
        totalDuration.inSeconds != other.totalDuration.inSeconds ||
        canSeek != other.canSeek) {
      return false;
    }
    if (scrubHoverX == null && other.scrubHoverX == null) return true;
    if (scrubHoverX == null || other.scrubHoverX == null) return false;
    return (scrubHoverX! - other.scrubHoverX!).abs() < 0.25;
  }

  @override
  int get hashCode => Object.hash(
    currentTime.inSeconds,
    totalDuration.inSeconds,
    canSeek,
    scrubHoverX?.round(),
  );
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
                      child: PolyLiquidLoader(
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
        final t = widget.track;
        final want = !_liked;
        setState(() => _liked = want);
        try {
          final v = await toggleTrackFavoriteWithWave(t);
          favoritesVersion.value++;
          if (v) {
            unawaited(OfflineManager.instance.onTrackAddedToFavorites(t));
          }
          if (mounted &&
              widget.track.source == t.source &&
              widget.track.id == t.id &&
              v != want) {
            setState(() => _liked = v);
          }
        } catch (_) {
          if (mounted &&
              widget.track.source == t.source &&
              widget.track.id == t.id) {
            setState(() => _liked = !want);
          }
        }
      },
      icon: PolyMinimalIcon(
        PolyIconKind.heart,
        size: 17.5,
        active: _liked,
        color: _liked
            ? (isDualAccentPreset() ? cs.tertiary : const Color(0xFFFF3B30))
            : cs.onSurfaceVariant,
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
    final lava = isLavaGlassPreset();
    final bgColor = lava ? LavaGlassPalette.satinWhite : cs.onSurface;
    final fgColor = lava ? LavaGlassPalette.satinInk : cs.surface;
    return DesktopTapScale(
      pressedScale: 0.92,
      hoverScale: 1.04,
      child: Material(
        color: bgColor,
        shape: const CircleBorder(),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed,
          child: SizedBox.square(
            dimension: 40,
            child: Center(
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 180),
                switchInCurve: Curves.easeOutBack,
                switchOutCurve: Curves.easeInCubic,
                transitionBuilder: (child, anim) => FadeTransition(
                  opacity: anim,
                  child: ScaleTransition(
                    scale: Tween<double>(begin: 0.65, end: 1.0).animate(anim),
                    child: child,
                  ),
                ),
                child: loading
                    ? SizedBox.square(
                        key: const ValueKey('bar_loading'),
                        dimension: 16,
                        child: PolyLiquidLoader(
                          strokeWidth: 2.0,
                          color: fgColor,
                        ),
                      )
                    : Icon(
                        playing
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                        key: ValueKey(playing ? 'bar_pause' : 'bar_play'),
                        size: 22,
                        color: fgColor,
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
    this.tooltip,
    required this.icon,
    this.minimalIcon,
    this.active = false,
    this.size = 34,
    this.iconSize = 18.5,
    required this.onPressed,
  });

  final String? tooltip;
  final IconData icon;
  final PolyIconKind? minimalIcon;
  final bool active;
  final double size;
  final double iconSize;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final color = onPressed == null
        ? cs.onSurfaceVariant.withValues(alpha: 0.34)
        : (active ? cs.onSurface : cs.onSurfaceVariant);
    return DesktopTapScale(
      pressedScale: 0.92,
      enabled: onPressed != null,
      child: IconButton(
        tooltip: tooltip,
        style: IconButton.styleFrom(
          minimumSize: Size.square(size),
          fixedSize: Size.square(size),
          padding: EdgeInsets.zero,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
          backgroundColor: active
              ? cs.onSurface.withValues(alpha: 0.085)
              : Colors.transparent,
          hoverColor: cs.onSurface.withValues(alpha: 0.075),
        ),
        onPressed: onPressed,
        icon: minimalIcon != null
            ? PolyMinimalIcon(
                minimalIcon!,
                size: iconSize,
                color: color,
                active: active,
              )
            : Icon(icon, size: iconSize, color: color),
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
              minimalIcon: PolyIconKind.together,
              iconSize: 18,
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
    return content;
  }
}

class _PlayerMoreEntry {
  const _PlayerMoreEntry.item({
    required this.icon,
    required this.label,
    required this.onTap,
    this.trailingValue,
    this.enabled = true,
    this.showDot = false,
  }) : isDivider = false;

  const _PlayerMoreEntry.divider()
      : isDivider = true,
        icon = null,
        label = '',
        trailingValue = null,
        enabled = true,
        showDot = false,
        onTap = null;

  final bool isDivider;
  final IconData? icon;
  final String label;
  final String? trailingValue;
  final bool enabled;
  final bool showDot;
  final VoidCallback? onTap;
}

class _PlayerMorePopoverButton extends StatefulWidget {
  const _PlayerMorePopoverButton({required this.entries});

  final List<_PlayerMoreEntry> entries;

  @override
  State<_PlayerMorePopoverButton> createState() =>
      _PlayerMorePopoverButtonState();
}

class _PlayerMorePopoverButtonState extends State<_PlayerMorePopoverButton> {
  final GlobalKey _btnKey = GlobalKey();
  OverlayEntry? _overlayEntry;
  bool _hovered = false;

  bool get _isOpen => _overlayEntry != null;

  @override
  void dispose() {
    _removeOverlay();
    super.dispose();
  }

  void _removeOverlay() {
    _overlayEntry?.remove();
    _overlayEntry = null;
  }

  void _close() {
    if (_overlayEntry != null) {
      _removeOverlay();
      if (mounted) setState(() {});
    }
  }

  void _toggle() {
    if (_isOpen) {
      _close();
      return;
    }
    tick();
    final box = _btnKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    final origin = box.localToGlobal(Offset.zero);
    final size = box.size;
    final entriesSnapshot = List<_PlayerMoreEntry>.of(widget.entries);

    final entry = OverlayEntry(
      builder: (overlayCtx) => _PlayerMorePopoverOverlay(
        anchorRect: origin & size,
        entries: entriesSnapshot,
        onDismiss: _close,
      ),
    );
    Overlay.of(context, rootOverlay: true).insert(entry);
    setState(() => _overlayEntry = entry);
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? Colors.white : const Color(0xFF101012);
    final active = _isOpen || _hovered;

    return Tooltip(
      message: tr('Ещё'),
      waitDuration: const Duration(milliseconds: 520),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          key: _btnKey,
          behavior: HitTestBehavior.opaque,
          onTap: _toggle,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 140),
            curve: Curves.easeOutCubic,
            width: 30,
            height: 30,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: _isOpen
                  ? ink.withValues(alpha: isDark ? 0.11 : 0.08)
                  : _hovered
                      ? ink.withValues(alpha: isDark ? 0.065 : 0.045)
                      : Colors.transparent,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: _isOpen
                    ? ink.withValues(alpha: isDark ? 0.22 : 0.16)
                    : Colors.transparent,
                width: 1,
              ),
            ),
            child: Icon(
              Icons.more_horiz_rounded,
              size: 18,
              color: ink.withValues(alpha: active ? 0.94 : 0.62),
            ),
          ),
        ),
      ),
    );
  }
}

class _PlayerMorePopoverOverlay extends StatefulWidget {
  const _PlayerMorePopoverOverlay({
    required this.anchorRect,
    required this.entries,
    required this.onDismiss,
  });

  final Rect anchorRect;
  final List<_PlayerMoreEntry> entries;
  final VoidCallback onDismiss;

  @override
  State<_PlayerMorePopoverOverlay> createState() =>
      _PlayerMorePopoverOverlayState();
}

class _PlayerMorePopoverOverlayState extends State<_PlayerMorePopoverOverlay>
    with SingleTickerProviderStateMixin {
  late final AnimationController _anim;
  late final CurvedAnimation _curve;
  late final Animation<double> _fade;
  late final Animation<double> _scale;
  late final Animation<Offset> _slide;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    _anim = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 170),
      reverseDuration: const Duration(milliseconds: 120),
    );
    _curve = CurvedAnimation(parent: _anim, curve: Curves.easeOutCubic);
    _fade = _curve;
    _scale = Tween<double>(begin: 0.97, end: 1.0).animate(_curve);
    _slide = Tween<Offset>(
      begin: const Offset(0, 0.03),
      end: Offset.zero,
    ).animate(_curve);
    _anim.forward();
  }

  @override
  void dispose() {
    _curve.dispose();
    _anim.dispose();
    super.dispose();
  }

  Future<void> _dismiss([VoidCallback? after]) async {
    if (_closing) return;
    _closing = true;
    try {
      await _anim.reverse();
    } catch (_) {}
    if (!mounted) return;
    widget.onDismiss();
    after?.call();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final ink = isDark ? Colors.white : const Color(0xFF101012);
    final bg = isDark ? const Color(0xFF040405) : Colors.white;
    final border = isDark
        ? Colors.white.withValues(alpha: 0.14)
        : const Color(0xFF111214).withValues(alpha: 0.11);

    final media = MediaQuery.sizeOf(context);
    const double menuWidth = 262.0;
    final double left = (widget.anchorRect.right - menuWidth)
        .clamp(12.0, math.max(12.0, media.width - menuWidth - 12.0));
    final double bottom = (media.height - widget.anchorRect.top + 10.0)
        .clamp(12.0, math.max(12.0, media.height - 160.0));
    final double maxHeight =
        math.max(180.0, widget.anchorRect.top - 22.0);

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () => _dismiss(),
      },
      child: Focus(
        autofocus: true,
        child: Stack(
          children: [
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTap: () => _dismiss(),
                onSecondaryTap: () => _dismiss(),
              ),
            ),
            Positioned(
              left: left,
              bottom: bottom,
              width: menuWidth,
              child: FadeTransition(
                opacity: _fade,
                child: SlideTransition(
                  position: _slide,
                  child: ScaleTransition(
                    scale: _scale,
                    alignment: Alignment.bottomRight,
                    child: Material(
                      color: bg,
                      elevation: 0,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                        side: BorderSide(color: border, width: 1),
                      ),
                      shadowColor: Colors.transparent,
                      child: Container(
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(12),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black
                                  .withValues(alpha: isDark ? 0.68 : 0.14),
                              blurRadius: 28,
                              offset: const Offset(0, 12),
                            ),
                          ],
                        ),
                        child: ConstrainedBox(
                          constraints: BoxConstraints(maxHeight: maxHeight),
                          child: SingleChildScrollView(
                            padding: const EdgeInsets.all(5),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (final entry in widget.entries)
                                  if (entry.isDivider)
                                    Container(
                                      height: 1,
                                      margin: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 4,
                                      ),
                                      color: ink.withValues(
                                        alpha: isDark ? 0.08 : 0.07,
                                      ),
                                    )
                                  else
                                    _PlayerMoreMenuRow(
                                      entry: entry,
                                      isDark: isDark,
                                      ink: ink,
                                      onSelect: () {
                                        tick();
                                        _dismiss(entry.onTap);
                                      },
                                    ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PlayerMoreMenuRow extends StatefulWidget {
  const _PlayerMoreMenuRow({
    required this.entry,
    required this.isDark,
    required this.ink,
    required this.onSelect,
  });

  final _PlayerMoreEntry entry;
  final bool isDark;
  final Color ink;
  final VoidCallback onSelect;

  @override
  State<_PlayerMoreMenuRow> createState() => _PlayerMoreMenuRowState();
}

class _PlayerMoreMenuRowState extends State<_PlayerMoreMenuRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.entry.enabled;
    final ink = widget.ink;
    final hoverFill = widget.isDark
        ? Colors.white.withValues(alpha: 0.08)
        : Colors.black.withValues(alpha: 0.055);
    final trailing = widget.entry.trailingValue?.trim();

    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
      onEnter: (_) {
        if (enabled) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? widget.onSelect : null,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 100),
          height: 34,
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            color: _hovered && enabled ? hoverFill : Colors.transparent,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            children: [
              if (widget.entry.icon != null) ...[
                Icon(
                  widget.entry.icon,
                  size: 16.5,
                  color: ink.withValues(
                    alpha: !enabled
                        ? 0.25
                        : _hovered
                            ? 0.96
                            : 0.72,
                  ),
                ),
                const SizedBox(width: 10),
              ],
              Expanded(
                child: Text(
                  widget.entry.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    color: ink.withValues(
                      alpha: !enabled
                          ? 0.30
                          : _hovered
                              ? 1.0
                              : 0.90,
                    ),
                  ),
                ),
              ),
              if (trailing != null && trailing.isNotEmpty) ...[
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 88),
                  child: Text(
                    trailing,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w500,
                      color: ink.withValues(alpha: 0.44),
                    ),
                  ),
                ),
              ],
              if (widget.entry.showDot) ...[
                const SizedBox(width: 8),
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: ink.withValues(alpha: 0.92),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
