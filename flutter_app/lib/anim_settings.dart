import 'package:flutter/foundation.dart' show ValueNotifier;

import 'ambient_pulse.dart';
import 'art.dart' show configureArtCache;
import 'src/rust/api/library.dart' show getSetting, setSetting;

/// User-configurable UI animation & GPU motion quality tier.
enum AnimationQuality {
  /// Full smooth springs, glides, micro-interactions, and ambient pulse (default).
  smooth,

  /// Lightweight fades and throttled ambient pulse for lower-spec PCs/devices.
  reduced,

  /// Animations disabled everywhere (`MediaQuery.disableAnimations` + zero-tick pulse).
  off,
}

/// Controls when ambient animations (waves, glow pulse) pause automatically to
/// save CPU/GPU and battery.
enum AnimPausePolicy {
  /// Pause ambient animations when the window loses focus OR is minimized/hidden (default).
  unfocused,

  /// Pause ambient animations only when minimized, hidden to tray, or app is backgrounded.
  minimized,

  /// Never auto-pause ambient animations for window focus or background state.
  never,
}

/// Optional desktop player progress bar skin / audio-reactive companion.
enum ProgressBarCompanion {
  /// Default: clean inset spectral strip with capsule playhead and soft glow (E + C + A).
  none,

  /// Sculpted acoustic vertical micro-bars waveform in spectral gradient.
  waveform,

  /// Sports car with red trail, headlights, exhaust puffs, and 0.65s reverse mode.
  car,

  /// Audio-reactive bouncing rubber duck companion.
  duck,

  /// Nyan cat sprite with 6-stripe 10px wavy pixel rainbow trail.
  nyan,

  /// Cosmic starship with `#9B84EC -> #52B6FF` gradient trail & twinkling stardust.
  cosmic,
}

const String animQualitySettingKey = 'ui_anim_quality';
const String animPausePolicySettingKey = 'ui_anim_pause_policy';
const String progressBarCompanionSettingKey = 'ui_desktop_progress_companion';
const String snowEnabledSettingKey = 'ui_ny_snow_v1';

/// Active global animation quality tier (defaults to smooth «Плавно»).
final ValueNotifier<AnimationQuality> animQuality =
    ValueNotifier<AnimationQuality>(AnimationQuality.smooth);

/// Active background/focus pause policy (defaults to «Неактивно»).
final ValueNotifier<AnimPausePolicy> animPausePolicy =
    ValueNotifier<AnimPausePolicy>(AnimPausePolicy.unfocused);

/// Active desktop player progress bar companion skin (defaults to standard yellow bar).
final ValueNotifier<ProgressBarCompanion> progressBarCompanion =
    ValueNotifier<ProgressBarCompanion>(ProgressBarCompanion.none);

/// Festive New Year snowfall UI overlay toggle (enabled by default).
final ValueNotifier<bool> snowEnabled = ValueNotifier<bool>(true);

AnimationQuality parseAnimQuality(String? raw) => switch (raw?.trim()) {
  'reduced' => AnimationQuality.reduced,
  'off' => AnimationQuality.off,
  _ => AnimationQuality.smooth,
};

AnimPausePolicy parseAnimPausePolicy(String? raw) => switch (raw?.trim()) {
  'minimized' => AnimPausePolicy.minimized,
  'never' => AnimPausePolicy.never,
  _ => AnimPausePolicy.unfocused,
};

ProgressBarCompanion parseProgressBarCompanion(String? raw) =>
    switch (raw?.trim()) {
      'waveform' => ProgressBarCompanion.waveform,
      'car' => ProgressBarCompanion.car,
      'duck' => ProgressBarCompanion.duck,
      'nyan' => ProgressBarCompanion.nyan,
      'cosmic' => ProgressBarCompanion.cosmic,
      _ => ProgressBarCompanion.none,
    };

bool parseSnowEnabled(String? raw) {
  final trimmed = raw?.trim();
  if (trimmed == '0' || trimmed == 'false') return false;
  return true;
}

bool get isSmoothMotion => animQuality.value == AnimationQuality.smooth;

bool get isReducedMotion => animQuality.value != AnimationQuality.smooth;

bool get isAnimationsOff => animQuality.value == AnimationQuality.off;

Future<void> loadAnimQuality() async {
  AnimationQuality loaded = AnimationQuality.smooth;
  AnimPausePolicy loadedPause = AnimPausePolicy.unfocused;
  ProgressBarCompanion loadedCompanion = ProgressBarCompanion.none;
  bool loadedSnow = true;
  try {
    loaded = parseAnimQuality(await getSetting(key: animQualitySettingKey));
  } catch (_) {}
  try {
    loadedPause = parseAnimPausePolicy(
      await getSetting(key: animPausePolicySettingKey),
    );
  } catch (_) {}
  try {
    loadedCompanion = parseProgressBarCompanion(
      await getSetting(key: progressBarCompanionSettingKey),
    );
  } catch (_) {}
  try {
    loadedSnow = parseSnowEnabled(
      await getSetting(key: snowEnabledSettingKey),
    );
  } catch (_) {}
  animQuality.value = loaded;
  animPausePolicy.value = loadedPause;
  progressBarCompanion.value = loadedCompanion;
  snowEnabled.value = loadedSnow;
  AmbientPulse.instance.applyQuality(loaded);
  configureArtCache(loaded);
}

Future<void> setAnimQuality(AnimationQuality next) async {
  if (animQuality.value != next) {
    animQuality.value = next;
  }
  AmbientPulse.instance.applyQuality(next);
  configureArtCache(next);
  try {
    await setSetting(key: animQualitySettingKey, value: next.name);
  } catch (_) {}
}

Future<void> setAnimPausePolicy(AnimPausePolicy next) async {
  if (animPausePolicy.value != next) {
    animPausePolicy.value = next;
  }
  try {
    await setSetting(key: animPausePolicySettingKey, value: next.name);
  } catch (_) {}
}

Future<void> setProgressBarCompanion(ProgressBarCompanion next) async {
  if (progressBarCompanion.value != next) {
    progressBarCompanion.value = next;
  }
  try {
    await setSetting(key: progressBarCompanionSettingKey, value: next.name);
  } catch (_) {}
}

Future<void> setSnowEnabled(bool next) async {
  if (snowEnabled.value != next) {
    snowEnabled.value = next;
  }
  try {
    await setSetting(key: snowEnabledSettingKey, value: next ? '1' : '0');
  } catch (_) {}
}
