import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'anim_settings.dart' show AnimationQuality;

/// Shared VSync-aligned pulse driving ambient visual motion.
///
/// Runs at full native VSync frame rate (`Duration.zero`, zero timer throttling)
/// in `smooth` mode, throttles via `Timer` in `reduced`, and schedules zero
/// timers or frame callbacks (`0.0%` GPU) when `off` or when no listener is
/// subscribed.
class AmbientPulse {
  AmbientPulse._();

  static final AmbientPulse instance = AmbientPulse._();

  static bool get isWidgetTest =>
      WidgetsBinding.instance.runtimeType.toString().contains('Test');

  Duration _idlePeriod = Duration.zero;
  Duration _activePeriod = Duration.zero;

  final Set<VoidCallback> _idleListeners = <VoidCallback>{};
  final Set<VoidCallback> _activeListeners = <VoidCallback>{};

  Timer? _timer;
  Duration? _timerPeriod;
  DateTime? _lastTickAt;
  Duration? _lastVsyncStamp;
  bool _useVsync = true;
  int? _frameCallbackId;
  int _frameToken = 0;
  bool _paused = false;
  bool _forceDisabled = false;

  /// Test hook allowing unit tests to exercise the real VSync scheduling path.
  @visibleForTesting
  bool debugBypassWidgetTestGuard = false;

  bool get _skipForWidgetTest => isWidgetTest && !debugBypassWidgetTestGuard;

  @visibleForTesting
  bool get debugHasScheduledFrame => _frameCallbackId != null;

  /// Notifies ticker-based overlays (e.g. [SnowOverlay]) whenever global
  /// ambient motion pauses or resumes so they never stay frozen after startup.
  final ValueNotifier<bool> pausedListenable = ValueNotifier<bool>(false);

  /// Time delta (seconds) for the current pulse tick.
  double lastDtSec = 1.0 / 120.0;

  /// Accumulated elapsed time (seconds) across active ticks.
  double elapsedSec = 0.0;

  bool get forceDisabled => _forceDisabled;

  bool get isPaused => _paused;

  bool get usesVsync => _useVsync;

  Duration get currentIdlePeriod => _idlePeriod;

  Duration get currentActivePeriod => _activePeriod;

  void setPaused(bool paused) {
    if (_paused == paused) return;
    _paused = paused;
    pausedListenable.value = paused;
    _reconcile();
  }

  void setForceDisabled(bool disabled) {
    if (_forceDisabled == disabled) return;
    _forceDisabled = disabled;
    if (disabled) {
      _useVsync = false;
    }
    _reconcile();
  }

  void applyQuality(AnimationQuality quality) {
    switch (quality) {
      case AnimationQuality.smooth:
        _useVsync = true;
        _activePeriod = Duration.zero;
        _idlePeriod = Duration.zero;
        _forceDisabled = false;
      case AnimationQuality.reduced:
        _useVsync = false;
        _activePeriod = const Duration(milliseconds: 85);
        _idlePeriod = const Duration(milliseconds: 160);
        _forceDisabled = false;
      case AnimationQuality.off:
        _useVsync = false;
        _forceDisabled = true;
    }
    _reconcile();
  }

  void subscribe(VoidCallback cb, {required bool highRate}) {
    if (_skipForWidgetTest) return;
    if (highRate) {
      _idleListeners.remove(cb);
      _activeListeners.add(cb);
    } else {
      _activeListeners.remove(cb);
      _idleListeners.add(cb);
    }
    _reconcile();
  }

  void unsubscribe(VoidCallback cb) {
    final removedIdle = _idleListeners.remove(cb);
    final removedActive = _activeListeners.remove(cb);
    if (!removedIdle && !removedActive) return;
    _reconcile();
  }

  void _cancelScheduledFrame() {
    final id = _frameCallbackId;
    _frameCallbackId = null;
    _frameToken++;
    if (id != null) {
      SchedulerBinding.instance.cancelFrameCallbackWithId(id);
    }
  }

  void _scheduleNextFrame() {
    if (_frameCallbackId != null) return;
    final token = ++_frameToken;
    _frameCallbackId = SchedulerBinding.instance.scheduleFrameCallback((ts) {
      _onVsyncFrame(ts, token);
    });
  }

  void _reconcile() {
    if (_paused ||
        _forceDisabled ||
        _skipForWidgetTest ||
        (_idleListeners.isEmpty && _activeListeners.isEmpty)) {
      _timer?.cancel();
      _timer = null;
      _timerPeriod = null;
      _lastTickAt = null;
      _lastVsyncStamp = null;
      _cancelScheduledFrame();
      return;
    }
    if (_useVsync) {
      _timer?.cancel();
      _timer = null;
      _timerPeriod = null;
      _lastTickAt = null;
      if (_frameCallbackId == null) {
        _scheduleNextFrame();
        SchedulerBinding.instance.ensureVisualUpdate();
      }
      return;
    }
    _cancelScheduledFrame();
    _lastVsyncStamp = null;
    final targetPeriod =
        _activeListeners.isNotEmpty ? _activePeriod : _idlePeriod;
    if (_timer != null && _timerPeriod == targetPeriod) return;
    _timer?.cancel();
    _timerPeriod = targetPeriod;
    _lastTickAt ??= DateTime.now();
    _timer = Timer.periodic(targetPeriod, _onTimer);
  }

  void _onVsyncFrame(Duration frameTimeStamp, int token) {
    if (token != _frameToken) return;
    _frameCallbackId = null;
    if (_paused ||
        _forceDisabled ||
        !_useVsync ||
        _skipForWidgetTest ||
        (_idleListeners.isEmpty && _activeListeners.isEmpty)) {
      _lastVsyncStamp = null;
      return;
    }
    final prev = _lastVsyncStamp;
    _lastVsyncStamp = frameTimeStamp;
    final rawDt = prev == null
        ? (1.0 / 120.0)
        : (frameTimeStamp - prev).inMicroseconds / 1000000.0;
    lastDtSec = rawDt.clamp(0.001, 0.1);
    elapsedSec += lastDtSec;

    _dispatch();

    if (!_paused &&
        !_forceDisabled &&
        _useVsync &&
        !_skipForWidgetTest &&
        (_idleListeners.isNotEmpty || _activeListeners.isNotEmpty) &&
        _frameCallbackId == null) {
      _scheduleNextFrame();
    }
  }

  void _onTimer(Timer _) {
    final now = DateTime.now();
    final prev = _lastTickAt;
    _lastTickAt = now;
    final rawDt = prev == null
        ? (_timerPeriod?.inMicroseconds ?? 85000) / 1e6
        : now.difference(prev).inMicroseconds / 1e6;
    lastDtSec = rawDt.clamp(0.005, 0.18);
    elapsedSec += lastDtSec;

    if (_activeListeners.isEmpty && _idleListeners.isEmpty) {
      _reconcile();
      return;
    }
    _dispatch();
  }

  void _dispatch() {
    final callbacks = <VoidCallback>[
      ..._activeListeners,
      ..._idleListeners,
    ];
    for (final cb in callbacks) {
      if (_activeListeners.contains(cb) || _idleListeners.contains(cb)) {
        cb();
      }
    }
  }
}
