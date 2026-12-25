// Interactive Mobile Theme Preset Studio — 3D Cylindrical Cover-Flow Wheel &
// Radial Liquid Metaball Constellation with vertical-bar spectrum scrubber.
//
// Accessible from Mobile Settings -> Оформление и иконка -> Пресеты тем.
// Zero idle GPU redraws: spring/scroll controllers tick only while interacting
// or settling, and `LavaWaveShaderView` pauses automatically when audio is idle.
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';

import 'anim_settings.dart' show isAnimationsOff, isReducedMotion;
import 'app_gradient.dart' show syncAccentToProfileTheme;
import 'i18n.dart';
import 'lava_glass.dart';
import 'poly_minimal_icons.dart';
import 'settings_page.dart' show tick;
import 'src/rust/api/library.dart' show setSetting;
import 'theme.dart';

enum ThemeStudioMode {
  wheel,
  constellation,
}

/// Compact hairline launcher row for «Библиотека тем · 9 тем →».
/// Matches Desktop Flow Surface (`_buildThemeLibraryLauncherCard`) with zero
/// grey blurred boxes, while preserving `ValueKey('open_theme_orb_studio')`
/// and active preset name for tests and 3D Studio navigation.
class MobileThemePresetLauncher extends StatelessWidget {
  const MobileThemePresetLauncher({
    super.key,
    this.persist = true,
    this.onTap,
  });

  final bool persist;
  final VoidCallback? onTap;

  void _openStudio(BuildContext context) {
    tick();
    Navigator.of(context).push(
      PageRouteBuilder<void>(
        transitionDuration: isAnimationsOff
            ? Duration.zero
            : const Duration(milliseconds: 280),
        reverseTransitionDuration: isAnimationsOff
            ? Duration.zero
            : const Duration(milliseconds: 220),
        pageBuilder: (_, _, _) => ThemeOrbStudioPage(persist: persist),
        transitionsBuilder: (_, anim, _, child) {
          final curved = CurvedAnimation(
            parent: anim,
            curve: Curves.easeOutCubic,
            reverseCurve: Curves.easeInCubic,
          );
          return FadeTransition(
            opacity: curved,
            child: ScaleTransition(
              scale: Tween<double>(begin: 0.96, end: 1.0).animate(curved),
              child: child,
            ),
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([themePreset, themeAccent]),
      builder: (context, _) {
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final ink = isDark ? const Color(0xFFF6F6F8) : const Color(0xFF101012);
        final ink2 = ink.withValues(alpha: isDark ? 0.56 : 0.58);
        final hairline = ink.withValues(alpha: isDark ? 0.09 : 0.11);
        final active =
            presetById(themePreset.value) ?? presetById(defaultThemePresetId)!;

        return Container(
          decoration: BoxDecoration(
            border: Border(
              top: BorderSide(color: hairline, width: 1),
              bottom: BorderSide(color: hairline, width: 1),
            ),
          ),
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              key: const ValueKey('open_theme_orb_studio'),
              hoverColor: ink.withValues(alpha: isDark ? 0.04 : 0.03),
              onTap: onTap ?? () => _openStudio(context),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 14),
                child: Row(
                  children: [
                    SizedBox(
                      width: 24,
                      child: Center(
                        child: PolyMinimalIcon(
                          PolyIconKind.palette,
                          size: 17.5,
                          color: ink2,
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            tr('Библиотека тем'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14.2,
                              fontWeight: FontWeight.w600,
                              color: ink,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  active.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12.2,
                                    color: ink2,
                                  ),
                                ),
                              ),
                              Flexible(
                                child: Text(
                                  ' · ${tr(active.subtitle)}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 12.2,
                                    color: ink2,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    Container(
                      height: 30,
                      padding: const EdgeInsets.symmetric(horizontal: 11),
                      decoration: BoxDecoration(
                        color: ink.withValues(alpha: isDark ? 0.055 : 0.045),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: ink.withValues(alpha: 0.12),
                          width: 1,
                        ),
                      ),
                      alignment: Alignment.center,
                      child: Text(
                        '${polyThemePresets.length} ${tr('тем')} →',
                        maxLines: 1,
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: ink.withValues(alpha: 0.88),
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
}

/// Fullscreen interactive Theme Preset Studio:
/// - **3D Vertical Cylindrical Roulette Wheel** (flick/scroll vertically, discs
///   tilt with perspective foreshortening around a bright centered orb).
/// - **Radial Liquid Metaball Constellation** (focused center orb linked to
///   surrounding theme orbs via flared viscous liquid bridges; pan or tap any
///   orb to morph it into focus).
/// - **Bottom Spectrum Scrubber Bar** (preset name, tag, interactive vertical-bar
///   waveform dial, apply checkmark, and skip-next button).
class ThemeOrbStudioPage extends StatefulWidget {
  const ThemeOrbStudioPage({
    super.key,
    this.initialMode = ThemeStudioMode.wheel,
    this.persist = true,
  });

  final ThemeStudioMode initialMode;
  final bool persist;

  @override
  State<ThemeOrbStudioPage> createState() => _ThemeOrbStudioPageState();
}

class _ThemeOrbStudioPageState extends State<ThemeOrbStudioPage>
    with TickerProviderStateMixin {
  late ThemeStudioMode _mode = widget.initialMode;

  /// Continuous unbounded wheel position; integer values align with presets
  /// modulo `polyThemePresets.length`.
  late final AnimationController _wheelCtrl;
  late final AnimationController _constellationMorphCtrl;
  late final AnimationController _panSpringCtrl;

  int _focusedIndex = 0;
  int _prevConstellationIndex = 0;
  late int _initialSavedIndex;
  Offset _panOffset = Offset.zero;
  Offset _panStartOffset = Offset.zero;
  bool _isScrubbingWave = false;

  static int _modIndex(int raw) {
    final len = polyThemePresets.length;
    return ((raw % len) + len) % len;
  }

  PolyThemePreset get _activePreset => polyThemePresets[_focusedIndex];

  @override
  void initState() {
    super.initState();
    final currentId = themePreset.value;
    final idx = polyThemePresets.indexWhere((p) => p.id == currentId);
    _focusedIndex = idx >= 0 ? idx : 0;
    _prevConstellationIndex = _focusedIndex;
    _initialSavedIndex = _focusedIndex;

    _wheelCtrl = AnimationController.unbounded(
      vsync: this,
      value: _focusedIndex.toDouble(),
    )..addListener(_onWheelTick);

    _constellationMorphCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 420),
      value: 1.0,
    );

    _panSpringCtrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 360),
    )..addListener(() {
        final t = Curves.easeOutBack.transform(_panSpringCtrl.value);
        setState(() {
          _panOffset = Offset.lerp(_panStartOffset, Offset.zero, t) ?? Offset.zero;
        });
      });
  }

  @override
  void dispose() {
    _wheelCtrl.removeListener(_onWheelTick);
    _wheelCtrl.dispose();
    _constellationMorphCtrl.dispose();
    _panSpringCtrl.dispose();
    super.dispose();
  }

  void _onWheelTick() {
    final nearest = _modIndex(_wheelCtrl.value.round());
    if (nearest != _focusedIndex) {
      HapticFeedback.selectionClick();
      setState(() {
        _prevConstellationIndex = _focusedIndex;
        _focusedIndex = nearest;
      });
      _applyPreset(polyThemePresets[nearest], silent: true);
    }
  }

  void _applyPreset(PolyThemePreset p, {bool silent = false}) {
    if (!silent) tick();
    if (themePreset.value != p.id) {
      themePreset.value = p.id;
      themeAccent.value = p.accentHex;
      if (widget.persist) {
        setSetting(key: 'ui_theme_preset', value: p.id);
        setSetting(key: 'ui_accent', value: p.accentHex);
        syncAccentToProfileTheme(p.accentHex);
      }
    }
  }

  void _snapWheelTo(double target, {double velocity = 0.0}) {
    final snapped = target.roundToDouble();
    if (isAnimationsOff) {
      _wheelCtrl.value = snapped;
      return;
    }
    final sim = SpringSimulation(
      const SpringDescription(mass: 1.0, stiffness: 260.0, damping: 26.0),
      _wheelCtrl.value,
      snapped,
      velocity,
      tolerance: const Tolerance(distance: 0.001, velocity: 0.005),
    );
    _wheelCtrl.animateWith(sim);
  }

  void _selectIndex(int targetModIndex) {
    final len = polyThemePresets.length;
    final cur = _wheelCtrl.value;
    final curMod = _modIndex(cur.round());
    var delta = targetModIndex - curMod;
    if (delta > len / 2) delta -= len;
    if (delta < -len / 2) delta += len;
    final targetWheel = cur.roundToDouble() + delta;

    if (targetModIndex != _focusedIndex) {
      HapticFeedback.selectionClick();
      setState(() {
        _prevConstellationIndex = _focusedIndex;
        _focusedIndex = targetModIndex;
      });
      _applyPreset(polyThemePresets[targetModIndex], silent: true);
      if (!isAnimationsOff) {
        _constellationMorphCtrl.forward(from: 0.0);
      } else {
        _constellationMorphCtrl.value = 1.0;
      }
    }
    _snapWheelTo(targetWheel);
  }

  void _stepNext() {
    tick();
    final next = _modIndex(_focusedIndex + 1);
    if (_mode == ThemeStudioMode.wheel) {
      _snapWheelTo(_wheelCtrl.value.roundToDouble() + 1.0);
    } else {
      _selectIndex(next);
    }
  }

  void _toggleMode() {
    tick();
    setState(() {
      _mode = _mode == ThemeStudioMode.wheel
          ? ThemeStudioMode.constellation
          : ThemeStudioMode.wheel;
      _panOffset = Offset.zero;
    });
    if (_mode == ThemeStudioMode.constellation && !isAnimationsOff) {
      _constellationMorphCtrl.forward(from: 0.0);
    }
  }

  void _handleWheelDragUpdate(DragUpdateDetails d) {
    _wheelCtrl.stop();
    // 102px vertical drag = 1 preset slot, smooth tactile feel like iPhone pin
    _wheelCtrl.value -= d.delta.dy / 102.0;
  }

  void _handleWheelDragEnd(DragEndDetails d) {
    final velSlotsPerSec = -(d.primaryVelocity ?? 0.0) / 102.0;
    final projected = _wheelCtrl.value + (velSlotsPerSec * 0.22).clamp(-4.5, 4.5);
    _snapWheelTo(projected, velocity: velSlotsPerSec.clamp(-12.0, 12.0));
  }

  void _handleConstellationPanUpdate(DragUpdateDetails d) {
    _panSpringCtrl.stop();
    setState(() {
      _panOffset = Offset(
        (_panOffset.dx + d.delta.dx * 0.55).clamp(-90.0, 90.0),
        (_panOffset.dy + d.delta.dy * 0.55).clamp(-90.0, 90.0),
      );
    });
  }

  void _handleConstellationPanEnd(DragEndDetails d) {
    _panStartOffset = _panOffset;
    if (isAnimationsOff) {
      setState(() => _panOffset = Offset.zero);
    } else {
      _panSpringCtrl.forward(from: 0.0);
    }
  }

  void _onWaveformScrub(double frac) {
    final len = polyThemePresets.length;
    final targetIdx = (frac * (len - 1)).round().clamp(0, len - 1);
    if (targetIdx != _focusedIndex) {
      _selectIndex(targetIdx);
    }
  }

  @override
  Widget build(BuildContext context) {
    final preset = _activePreset;
    final activeTint = preset.id == themePreset.value
        ? activePresetAccentOverride()
        : null;
    final accent = activeTint ?? preset.primary;
    final secondaryGlow = isLavaGlassPreset(preset.id)
        ? LavaGlassPalette.accentSecondary(activeTint)
        : (activeTint != null
            ? HSLColor.fromAHSL(
                1.0,
                harmonizedCompanionHue(
                  HSVColor.fromColor(activeTint).hue,
                  22.0,
                ),
                (HSVColor.fromColor(activeTint).saturation * 0.68)
                    .clamp(0.0, 0.80),
                0.72,
              ).toColor()
            : preset.tertiary);

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: const Color(0xFF040406),
        body: Stack(
          fit: StackFit.expand,
          children: [
            // 1. Live ambient color spill radiating from active theme orb
            Positioned.fill(
              child: IgnorePointer(
                child: AnimatedContainer(
                  duration: isAnimationsOff
                      ? Duration.zero
                      : const Duration(milliseconds: 420),
                  curve: Curves.easeOutCubic,
                  decoration: BoxDecoration(
                    gradient: RadialGradient(
                      center: const Alignment(0.0, -0.06),
                      radius: 0.72,
                      colors: [
                        accent.withValues(alpha: 0.22),
                        secondaryGlow.withValues(alpha: 0.07),
                        const Color(0xFF040406),
                      ],
                      stops: const [0.0, 0.42, 0.92],
                    ),
                  ),
                ),
              ),
            ),

            // 2. Main interactive stage (3D Vertical Wheel OR Liquid Constellation)
            Positioned.fill(
              child: AnimatedSwitcher(
                duration: isAnimationsOff
                    ? Duration.zero
                    : const Duration(milliseconds: 320),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                transitionBuilder: (child, anim) => FadeTransition(
                  opacity: anim,
                  child: ScaleTransition(
                    scale: Tween<double>(begin: 0.93, end: 1.0).animate(anim),
                    child: child,
                  ),
                ),
                child: _mode == ThemeStudioMode.wheel
                    ? _VerticalCylindricalWheelStage(
                        key: const ValueKey('studio_wheel_stage'),
                        wheelListenable: _wheelCtrl,
                        activePresetId: themePreset.value,
                        activeTint: activeTint,
                        onDragUpdate: _handleWheelDragUpdate,
                        onDragEnd: _handleWheelDragEnd,
                        onTapSlot: (slotIndex) {
                          final mod = _modIndex(slotIndex);
                          if (mod == _focusedIndex &&
                              (slotIndex - _wheelCtrl.value).abs() < 0.35) {
                            _applyPreset(polyThemePresets[mod]);
                            Navigator.of(context).maybePop();
                          } else {
                            _snapWheelTo(slotIndex.toDouble());
                          }
                        },
                      )
                    : _LiquidConstellationStage(
                        key: const ValueKey('studio_constellation_stage'),
                        focusedIndex: _focusedIndex,
                        prevIndex: _prevConstellationIndex,
                        morphAnimation: _constellationMorphCtrl,
                        panOffset: _panOffset,
                        activePresetId: themePreset.value,
                        activeTint: activeTint,
                        onPanUpdate: _handleConstellationPanUpdate,
                        onPanEnd: _handleConstellationPanEnd,
                        onSelectPreset: _selectIndex,
                        onConfirmFocused: () {
                          _applyPreset(_activePreset);
                          Navigator.of(context).maybePop();
                        },
                      ),
              ),
            ),

            // 3. Soft dark top/bottom vignettes so header & waveform bar read razor-sharp
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: 112,
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        const Color(0xFF040406).withValues(alpha: 0.92),
                        const Color(0xFF040406).withValues(alpha: 0.45),
                        Colors.transparent,
                      ],
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              height: 196,
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.bottomCenter,
                      end: Alignment.topCenter,
                      colors: [
                        const Color(0xFF040406).withValues(alpha: 0.96),
                        const Color(0xFF040406).withValues(alpha: 0.72),
                        Colors.transparent,
                      ],
                    ),
                  ),
                ),
              ),
            ),

            // 4. Minimal top header (Back + Mode Toggle + Reset)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: SafeArea(
                bottom: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
                  child: Row(
                    children: [
                      IconButton(
                        tooltip: tr('Назад'),
                        onPressed: () {
                          tick();
                          Navigator.of(context).maybePop();
                        },
                        icon: const Icon(
                          Icons.arrow_back_rounded,
                          color: Color(0xFFECEEF2),
                          size: 22,
                        ),
                      ),
                      const Spacer(),
                      if (_focusedIndex != _initialSavedIndex)
                        IconButton(
                          tooltip: tr('Вернуть исходную тему'),
                          onPressed: () => _selectIndex(_initialSavedIndex),
                          icon: Icon(
                            Icons.history_rounded,
                            color: Colors.white.withValues(alpha: 0.76),
                            size: 21,
                          ),
                        ),
                      IconButton(
                        key: const ValueKey('theme_studio_mode_toggle'),
                        tooltip: _mode == ThemeStudioMode.wheel
                            ? tr('Вид созвездия')
                            : tr('Вид колеса'),
                        onPressed: _toggleMode,
                        icon: _mode == ThemeStudioMode.wheel
                            ? const _ConstellationGlyph(
                                size: 22,
                                color: Color(0xFFECEEF2),
                              )
                            : const _WheelGlyph(
                                size: 22,
                                color: Color(0xFFECEEF2),
                              ),
                      ),
                    ],
                  ),
                ),
              ),
            ),

            // 5. Shared bottom studio metadata + interactive vertical-bar spectrum scrubber
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(18, 0, 18, 16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      // Row 1: Preset Name (left) + Mood/Tag (right), exact pin typography
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Row(
                          children: [
                            Expanded(
                              child: AnimatedSwitcher(
                                duration: isAnimationsOff
                                    ? Duration.zero
                                    : const Duration(milliseconds: 180),
                                layoutBuilder: (cur, prev) => Stack(
                                  alignment: Alignment.centerLeft,
                                  children: [...prev, ?cur],
                                ),
                                child: Row(
                                  key: ValueKey('title_${preset.id}'),
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Flexible(
                                      child: Text(
                                        preset.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 15,
                                          fontWeight: FontWeight.w800,
                                          letterSpacing: -0.2,
                                          color: Color(0xFFF6F7FA),
                                        ),
                                      ),
                                    ),
                                    const SizedBox(width: 6),
                                    _TinySquareBadge(
                                      icon: preset.special
                                          ? Icons.auto_awesome_rounded
                                          : Icons.palette_outlined,
                                      color: Colors.white.withValues(alpha: 0.72),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                            const SizedBox(width: 12),
                            AnimatedSwitcher(
                              duration: isAnimationsOff
                                  ? Duration.zero
                                  : const Duration(milliseconds: 180),
                              layoutBuilder: (cur, prev) => Stack(
                                alignment: Alignment.centerRight,
                                children: [...prev, ?cur],
                              ),
                              child: Row(
                                key: ValueKey('tag_${preset.id}'),
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    tr(preset.tag),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w600,
                                      color: Colors.white.withValues(alpha: 0.78),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  _TinySquareBadge(
                                    icon: Icons.north_east_rounded,
                                    color: Colors.white.withValues(alpha: 0.68),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 10),
                      // Row 2: Frosted dark pill with fine vertical-bar waveform dial
                      ClipRRect(
                        borderRadius: BorderRadius.circular(16),
                        child: Container(
                          height: 54,
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          decoration: BoxDecoration(
                            color: const Color(0xFF141519).withValues(alpha: 0.78),
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: Colors.white.withValues(alpha: 0.10),
                              width: 0.85,
                            ),
                          ),
                          child: Row(
                            children: [
                              Tooltip(
                                message: tr('Готово'),
                                child: InkWell(
                                  key: const ValueKey('theme_studio_apply_btn'),
                                  borderRadius: BorderRadius.circular(12),
                                  onTap: () {
                                    _applyPreset(preset);
                                    Navigator.of(context).maybePop();
                                  },
                                  child: SizedBox(
                                    width: 40,
                                    height: 42,
                                    child: Icon(
                                      Icons.check_rounded,
                                      size: 20,
                                      color: accent,
                                    ),
                                  ),
                                ),
                              ),
                              Expanded(
                                child: AnimatedBuilder(
                                  animation: _wheelCtrl,
                                  builder: (context, _) {
                                    final len = polyThemePresets.length;
                                    final frac = len <= 1
                                        ? 0.0
                                        : (_focusedIndex / (len - 1))
                                            .clamp(0.0, 1.0);
                                    return _WaveformPresetDial(
                                      progress: frac,
                                      accentColor: accent,
                                      scrubbing: _isScrubbingWave,
                                      onScrubStart: () => setState(
                                        () => _isScrubbingWave = true,
                                      ),
                                      onScrubUpdate: _onWaveformScrub,
                                      onScrubEnd: () => setState(
                                        () => _isScrubbingWave = false,
                                      ),
                                    );
                                  },
                                ),
                              ),
                              Tooltip(
                                message: tr('Следующая тема'),
                                child: InkWell(
                                  key: const ValueKey('theme_studio_next_btn'),
                                  borderRadius: BorderRadius.circular(12),
                                  onTap: _stepNext,
                                  child: SizedBox(
                                    width: 40,
                                    height: 42,
                                    child: Icon(
                                      Icons.skip_next_rounded,
                                      size: 21,
                                      color: Colors.white.withValues(alpha: 0.82),
                                    ),
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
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

// ───────────────────────────────────────── Mode 1: 3D Vertical Cylindrical Wheel

class _VerticalCylindricalWheelStage extends StatelessWidget {
  const _VerticalCylindricalWheelStage({
    super.key,
    required this.wheelListenable,
    required this.activePresetId,
    required this.activeTint,
    required this.onDragUpdate,
    required this.onDragEnd,
    required this.onTapSlot,
  });

  final Animation<double> wheelListenable;
  final String activePresetId;
  final Color? activeTint;
  final GestureDragUpdateCallback onDragUpdate;
  final GestureDragEndCallback onDragEnd;
  final ValueChanged<int> onTapSlot;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onVerticalDragUpdate: onDragUpdate,
      onVerticalDragEnd: onDragEnd,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final w = constraints.maxWidth;
          final h = constraints.maxHeight;
          final centerY = h * 0.47;
          final baseOrbSize = (math.min(w, h) * 0.44).clamp(132.0, 178.0);

          return AnimatedBuilder(
            animation: wheelListenable,
            builder: (context, _) {
              final pos = wheelListenable.value;
              final centerSlot = pos.round();
              const halfSpan = 5;

              // Build slots sorted by descending |distance| so center orb
              // always paints cleanly on top of adjacent foreshortened discs.
              final slots = <int>[
                for (var i = centerSlot - halfSpan;
                    i <= centerSlot + halfSpan;
                    i++)
                  i,
              ]..sort((a, b) => (b - pos).abs().compareTo((a - pos).abs()));

              final len = polyThemePresets.length;
              return Stack(
                clipBehavior: Clip.none,
                alignment: Alignment.center,
                children: [
                  for (final slot in slots)
                    _buildWheelDisc(
                      slot: slot,
                      d: slot - pos,
                      preset: polyThemePresets[((slot % len) + len) % len],
                      centerX: w * 0.5,
                      centerY: centerY,
                      baseSize: baseOrbSize,
                    ),
                ],
              );
            },
          );
        },
      ),
    );
  }

  Widget _buildWheelDisc({
    required int slot,
    required double d,
    required PolyThemePreset preset,
    required double centerX,
    required double centerY,
    required double baseSize,
  }) {
    final absD = d.abs();
    final sign = d >= 0 ? 1.0 : -1.0;

    // Non-linear vertical cylindrical projection matching the pin:
    // Center disc is flat & commanding; ±1 tucks tight with heavy X-tilt;
    // ±2..±5 stack into compressed foreshortened vinyl ellipses up & down.
    final dy = sign *
        (baseSize * 0.57 * math.pow(absD, 0.72) +
            baseSize * 0.045 * absD);

    // 3D perspective X-axis tilt: 0 at center, steepening rapidly for neighbors
    final tiltRad = -sign * (1.16 * (1.0 - math.exp(-absD * 1.48)));
    final scale = (1.0 - 0.11 * math.pow(absD, 0.65)).clamp(0.56, 1.0);
    final opacity = (1.0 - math.pow((absD / 5.4).clamp(0.0, 1.0), 1.9))
        .clamp(0.0, 1.0);
    final isFocused = absD < 0.36;

    final matrix = Matrix4.identity()
      ..setEntry(3, 2, 0.0022)
      ..rotateX(tiltRad);

    final discSize = baseSize * scale;

    Widget orb = ThemePresetOrb(
      preset: preset,
      size: discSize,
      active: isFocused,
      showRing: isFocused,
      enableLiveShader: isFocused && isLavaGlassPreset(preset.id),
      accentOverride: preset.id == activePresetId ? activeTint : null,
    );

    // Subtle edge softness on far top/bottom discs (just like camera DOF in pin)
    if (absD > 3.1 && !isReducedMotion && !isAnimationsOff) {
      final blurSigma = ((absD - 3.1) * 1.4).clamp(0.0, 3.2);
      orb = ImageFiltered(
        imageFilter: ui.ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
        child: orb,
      );
    }

    return Positioned(
      left: centerX - discSize * 0.5,
      top: centerY + dy - discSize * 0.5,
      width: discSize,
      height: discSize,
      child: Opacity(
        opacity: opacity,
        child: Transform(
          alignment: Alignment.center,
          transform: matrix,
          child: GestureDetector(
            onTap: () => onTapSlot(slot),
            child: orb,
          ),
        ),
      ),
    );
  }
}

// ───────────────────────────────────────── Mode 2: Radial Liquid Constellation

class _LiquidConstellationStage extends StatelessWidget {
  const _LiquidConstellationStage({
    super.key,
    required this.focusedIndex,
    required this.prevIndex,
    required this.morphAnimation,
    required this.panOffset,
    required this.activePresetId,
    required this.activeTint,
    required this.onPanUpdate,
    required this.onPanEnd,
    required this.onSelectPreset,
    required this.onConfirmFocused,
  });

  final int focusedIndex;
  final int prevIndex;
  final Animation<double> morphAnimation;
  final Offset panOffset;
  final String activePresetId;
  final Color? activeTint;
  final GestureDragUpdateCallback onPanUpdate;
  final GestureDragEndCallback onPanEnd;
  final ValueChanged<int> onSelectPreset;
  final VoidCallback onConfirmFocused;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onPanUpdate: onPanUpdate,
      onPanEnd: onPanEnd,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final w = constraints.maxWidth;
          final h = constraints.maxHeight;
          final minDim = math.min(w, h);
          final center = Offset(w * 0.5, h * 0.45) + panOffset * 0.55;
          final centerRadius = (minDim * 0.165).clamp(52.0, 68.0);
          final satRadius = (minDim * 0.082).clamp(26.0, 34.0);
          final orbitR = (minDim * 0.365).clamp(112.0, 152.0);

          return AnimatedBuilder(
            animation: morphAnimation,
            builder: (context, _) {
              final t = Curves.easeOutBack
                  .transform(morphAnimation.value.clamp(0.0, 1.0))
                  .clamp(0.0, 1.15);

              // Collect satellite indices (every preset other than focusedIndex)
              final satellites = <int>[
                for (var i = 0; i < polyThemePresets.length; i++)
                  if (i != focusedIndex) i,
              ];

              // Organic satellite positions with subtle parallax shift from pan
              final satNodes = <_ConstellationNode>[];
              for (var k = 0; k < satellites.length; k++) {
                final idx = satellites[k];
                final angle = -math.pi * 0.5 + (k * 2.0 * math.pi / satellites.length);
                // Slight organic eccentricity so it feels like the pin's living constellation
                final radialJitter = (k.isEven ? 1.04 : 0.94) * orbitR;
                final parallax = panOffset * (k.isEven ? 0.35 : -0.22);
                final targetPos = center +
                    Offset(
                      math.cos(angle) * radialJitter,
                      math.sin(angle) * radialJitter,
                    ) +
                    parallax;
                // Bloom smoothly outward from center during morph
                final animatedPos = Offset.lerp(
                  center + Offset(math.cos(angle) * orbitR * 0.72, math.sin(angle) * orbitR * 0.72),
                  targetPos,
                  t.clamp(0.0, 1.0),
                )!;
                satNodes.add(
                  _ConstellationNode(
                    index: idx,
                    preset: polyThemePresets[idx],
                    center: animatedPos,
                    radius: satRadius,
                  ),
                );
              }

              final focusedPreset = polyThemePresets[focusedIndex];
              final focusedTint =
                  focusedPreset.id == activePresetId ? activeTint : null;
              final focusedDiameter = centerRadius * 2.0 * (0.86 + 0.14 * t.clamp(0.0, 1.05));

              return Stack(
                clipBehavior: Clip.none,
                children: [
                  // 1. Flared concave liquid metaball tethers connecting center <-> satellites
                  Positioned.fill(
                    child: IgnorePointer(
                      child: CustomPaint(
                        painter: _MetaballConstellationPainter(
                          hubCenter: center,
                          hubRadius: focusedDiameter * 0.5,
                          hubColor: focusedTint ?? focusedPreset.primary,
                          satellites: satNodes,
                        ),
                      ),
                    ),
                  ),

                  // 2. Surrounding satellite theme orbs
                  for (final node in satNodes)
                    Positioned(
                      left: node.center.dx - node.radius,
                      top: node.center.dy - node.radius,
                      width: node.radius * 2.0,
                      height: node.radius * 2.0,
                      child: GestureDetector(
                        key: ValueKey('constellation_orb_${node.preset.id}'),
                        onTap: () => onSelectPreset(node.index),
                        child: Opacity(
                          opacity: 0.86,
                          child: ThemePresetOrb(
                            preset: node.preset,
                            size: node.radius * 2.0,
                            active: false,
                            showRing: false,
                            enableLiveShader: false,
                            accentOverride: node.preset.id == activePresetId
                                ? activeTint
                                : null,
                          ),
                        ),
                      ),
                    ),

                  // 3. Focused center orb with luminous halo & subtle center expand/confirm button
                  Positioned(
                    left: center.dx - focusedDiameter * 0.5,
                    top: center.dy - focusedDiameter * 0.5,
                    width: focusedDiameter,
                    height: focusedDiameter,
                    child: GestureDetector(
                      key: ValueKey('constellation_hub_${focusedPreset.id}'),
                      onTap: onConfirmFocused,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          ThemePresetOrb(
                            preset: focusedPreset,
                            size: focusedDiameter,
                            active: true,
                            showRing: true,
                            enableLiveShader: isLavaGlassPreset(focusedPreset.id),
                            accentOverride: focusedTint,
                          ),
                          // Frosted central expand/apply badge (matching the pin's ↗↙ pill!)
                          Container(
                            width: 34,
                            height: 34,
                            decoration: BoxDecoration(
                              color: Colors.black.withValues(alpha: 0.42),
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.24),
                                width: 0.9,
                              ),
                            ),
                            alignment: Alignment.center,
                            child: const Icon(
                              Icons.open_in_full_rounded,
                              size: 16,
                              color: Color(0xFFF6F7FA),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              );
            },
          );
        },
      ),
    );
  }
}

class _ConstellationNode {
  const _ConstellationNode({
    required this.index,
    required this.preset,
    required this.center,
    required this.radius,
  });

  final int index;
  final PolyThemePreset preset;
  final Offset center;
  final double radius;
}

/// Paints organic concave flared liquid/metaball bridges connecting the hub
/// circle to each satellite circle, plus delicate secondary filaments between
/// adjacent satellites — matching the pin's viscous dark-silver web bridges.
class _MetaballConstellationPainter extends CustomPainter {
  _MetaballConstellationPainter({
    required this.hubCenter,
    required this.hubRadius,
    required this.hubColor,
    required this.satellites,
  });

  final Offset hubCenter;
  final double hubRadius;
  final Color hubColor;
  final List<_ConstellationNode> satellites;

  @override
  void paint(Canvas canvas, Size size) {
    for (final sat in satellites) {
      _drawMetaballBridge(
        canvas,
        c1: hubCenter,
        r1: hubRadius * 0.96,
        c2: sat.center,
        r2: sat.radius * 0.94,
        color1: hubColor,
        color2: sat.preset.primary,
        strength: 1.0,
      );
    }

    // Subtle secondary tethers between consecutive satellites (gives that organic
    // spiderweb / constellation tension seen in frames 9 & 12 of the pin).
    if (satellites.length >= 3) {
      for (var i = 0; i < satellites.length; i++) {
        final a = satellites[i];
        final b = satellites[(i + 1) % satellites.length];
        _drawMetaballBridge(
          canvas,
          c1: a.center,
          r1: a.radius * 0.80,
          c2: b.center,
          r2: b.radius * 0.80,
          color1: a.preset.primary,
          color2: b.preset.primary,
          strength: 0.34,
        );
      }
    }
  }

  void _drawMetaballBridge(
    Canvas canvas, {
    required Offset c1,
    required double r1,
    required Offset c2,
    required double r2,
    required Color color1,
    required Color color2,
    required double strength,
  }) {
    final diff = c2 - c1;
    final dist = diff.distance;
    if (dist <= (r1 - r2).abs() + 2.0) return;

    final dir = diff / dist;
    final perp = Offset(-dir.dy, dir.dx);

    // Flared anchor angles on each circle (wider spread = richer viscous flare)
    final spread1 = (0.48 * strength + 0.16).clamp(0.18, 0.56);
    final spread2 = (0.56 * strength + 0.18).clamp(0.20, 0.62);

    Offset pointOnCircle(Offset c, double r, double angleOffset) {
      final ca = math.cos(angleOffset);
      final sa = math.sin(angleOffset);
      return c + Offset(dir.dx * ca - dir.dy * sa, dir.dx * sa + dir.dy * ca) * r;
    }

    final p1A = pointOnCircle(c1, r1, spread1);
    final p1B = pointOnCircle(c1, r1, -spread1);
    final p2A = pointOnCircle(c2, r2, math.pi - spread2);
    final p2B = pointOnCircle(c2, r2, -(math.pi - spread2));

    // Midpoint pinch waist (narrower as distance grows — true liquid tension)
    final gapRatio = ((dist - r1 - r2) / 140.0).clamp(0.0, 1.0);
    final waistHalf = (3.4 - gapRatio * 2.1) * strength;
    final mid = Offset.lerp(c1 + dir * r1, c2 - dir * r2, 0.52)!;
    final waistA = mid + perp * waistHalf;
    final waistB = mid - perp * waistHalf;

    final path = Path()
      ..moveTo(p1A.dx, p1A.dy)
      ..quadraticBezierTo(waistA.dx, waistA.dy, p2A.dx, p2A.dy)
      ..lineTo(p2B.dx, p2B.dy)
      ..quadraticBezierTo(waistB.dx, waistB.dy, p1B.dx, p1B.dy)
      ..close();

    final grad = ui.Gradient.linear(
      c1 + dir * r1,
      c2 - dir * r2,
      [
        Color.lerp(Colors.white, color1, 0.35)!
            .withValues(alpha: 0.24 * strength),
        Colors.white.withValues(alpha: 0.14 * strength),
        Color.lerp(Colors.white, color2, 0.35)!
            .withValues(alpha: 0.20 * strength),
      ],
      const [0.0, 0.5, 1.0],
    );

    canvas.drawPath(path, Paint()..shader = grad);

    // Subtle specular filament along both concave sides
    final edgePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.75
      ..color = Colors.white.withValues(alpha: 0.14 * strength);
    canvas.drawPath(
      Path()
        ..moveTo(p1A.dx, p1A.dy)
        ..quadraticBezierTo(waistA.dx, waistA.dy, p2A.dx, p2A.dy),
      edgePaint,
    );
    canvas.drawPath(
      Path()
        ..moveTo(p1B.dx, p1B.dy)
        ..quadraticBezierTo(waistB.dx, waistB.dy, p2B.dx, p2B.dy),
      edgePaint,
    );
  }

  @override
  bool shouldRepaint(covariant _MetaballConstellationPainter oldDelegate) =>
      oldDelegate.hubCenter != hubCenter ||
      oldDelegate.hubRadius != hubRadius ||
      oldDelegate.hubColor != hubColor ||
      oldDelegate.satellites.length != satellites.length;
}

// ───────────────────────────────────────── Theme Preset Circular Visual Orb

/// Renders each theme preset as a lush circular editorial disc/orb:
/// - `Lava Graphite`: grainy fiery-amber / cream / ice-teal lava-lamp wave orb.
/// - Other 6 presets: deep dark-surface nebula disc with concentric vinyl grooves
///   and luminous accent rim.
class ThemePresetOrb extends StatelessWidget {
  const ThemePresetOrb({
    super.key,
    required this.preset,
    required this.size,
    this.active = false,
    this.showRing = false,
    this.enableLiveShader = false,
    this.accentOverride,
  });

  final PolyThemePreset preset;
  final double size;
  final bool active;
  final bool showRing;
  final bool enableLiveShader;
  final Color? accentOverride;

  @override
  Widget build(BuildContext context) {
    final primaryCol = accentOverride ?? preset.primary;
    final rimColor = showRing
        ? Color.lerp(Colors.white, primaryCol, 0.42)!
            .withValues(alpha: active ? 0.82 : 0.35)
        : Colors.white.withValues(alpha: 0.14);

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        boxShadow: active
            ? [
                BoxShadow(
                  color: primaryCol.withValues(alpha: 0.34),
                  blurRadius: size * 0.28,
                  spreadRadius: 1,
                ),
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.55),
                  blurRadius: 18,
                  offset: const Offset(0, 8),
                ),
              ]
            : [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.45),
                  blurRadius: 10,
                  offset: const Offset(0, 4),
                ),
              ],
      ),
      child: ClipOval(
        child: Stack(
          fit: StackFit.expand,
          children: [
            if (isLavaGlassPreset(preset.id) && enableLiveShader)
              const LavaWaveShaderView(
                mode: LavaWaveMode.mobileHero,
                grain: 0.048,
              )
            else
              CustomPaint(
                painter: _PresetOrbArtPainter(
                  preset: preset,
                  accentOverride: accentOverride,
                ),
              ),
            // Crisp hairline optical glass rim (zero gaudy Vista gloss)
            DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: rimColor,
                  width: showRing ? 1.5 : 0.9,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PresetOrbArtPainter extends CustomPainter {
  _PresetOrbArtPainter({required this.preset, this.accentOverride});

  final PolyThemePreset preset;
  final Color? accentOverride;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final c = size.center(Offset.zero);
    final r = size.shortestSide * 0.5;
    final primaryCol = accentOverride ?? preset.primary;

    // 1. Deep dark base surface
    canvas.drawRect(rect, Paint()..color = preset.surface);

    if (isLavaGlassPreset(preset.id)) {
      final tint = accentOverride;
      final coreCol = tint != null
          ? LavaGlassPalette.accentBright(tint)
          : const Color(0xFFFFEBD0);
      final warmCol = tint ?? const Color(0xFFF06420);
      final deepWarmCol = tint != null
          ? Color.lerp(Colors.black, tint, 0.34)!
          : const Color(0xFF4B150B);
      final coolCol = tint != null
          ? LavaGlassPalette.accentSecondary(tint)
          : const Color(0xFF75C4DE);
      final deepCoolCol = tint != null
          ? Color.lerp(Colors.black, coolCol, 0.44)!
          : const Color(0xFF1D4073);

      // Static crisp Lava Graphite thermal swirl for non-shader mini orbs
      final fireRect = Rect.fromCircle(
        center: Offset(c.dx - r * 0.18, c.dy - r * 0.24),
        radius: r * 0.95,
      );
      canvas.drawCircle(
        fireRect.center,
        fireRect.width * 0.5,
        Paint()
          ..shader = RadialGradient(
            colors: [
              coreCol.withValues(alpha: 0.92),
              warmCol.withValues(alpha: 0.85),
              deepWarmCol.withValues(alpha: 0.30),
              Colors.transparent,
            ],
            stops: const [0.0, 0.34, 0.68, 1.0],
          ).createShader(fireRect),
      );
      final tealRect = Rect.fromCircle(
        center: Offset(c.dx + r * 0.28, c.dy + r * 0.28),
        radius: r * 0.92,
      );
      canvas.drawCircle(
        tealRect.center,
        tealRect.width * 0.5,
        Paint()
          ..shader = RadialGradient(
            colors: [
              coolCol.withValues(alpha: 0.85),
              deepCoolCol.withValues(alpha: 0.55),
              Colors.transparent,
            ],
            stops: const [0.0, 0.52, 1.0],
          ).createShader(tealRect),
      );
    } else {
      final containerCol = accentOverride != null
          ? Color.lerp(Colors.black, primaryCol, 0.34)!
          : preset.primaryContainer;
      final secondaryCol = accentOverride != null
          ? HSLColor.fromAHSL(
              1.0,
              harmonizedCompanionHue(
                HSVColor.fromColor(accentOverride!).hue,
                22.0,
              ),
              (HSVColor.fromColor(accentOverride!).saturation * 0.68)
                  .clamp(0.0, 0.80),
              0.72,
            ).toColor()
          : preset.tertiary;

      // 2. Luminous off-center editorial primary nebula
      final primaryCenter = Offset(c.dx - r * 0.22, c.dy - r * 0.22);
      canvas.drawCircle(
        primaryCenter,
        r * 1.05,
        Paint()
          ..shader = RadialGradient(
            colors: [
              Color.lerp(Colors.white, primaryCol, 0.58)!
                  .withValues(alpha: 0.88),
              primaryCol.withValues(alpha: 0.66),
              containerCol.withValues(alpha: 0.34),
              Colors.transparent,
            ],
            stops: const [0.0, 0.32, 0.68, 1.0],
          ).createShader(Rect.fromCircle(center: primaryCenter, radius: r * 1.05)),
      );

      // 3. Secondary cool/warm counter-glow on opposite side
      final secCenter = Offset(c.dx + r * 0.34, c.dy + r * 0.32);
      canvas.drawCircle(
        secCenter,
        r * 0.85,
        Paint()
          ..shader = RadialGradient(
            colors: [
              secondaryCol.withValues(alpha: 0.62),
              preset.secondaryContainer.withValues(alpha: 0.28),
              Colors.transparent,
            ],
            stops: const [0.0, 0.55, 1.0],
          ).createShader(Rect.fromCircle(center: secCenter, radius: r * 0.85)),
      );
    }

    // 4. Delicate concentric vinyl/optical grooves
    final groovePaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 0.7
      ..color = (preset.brightness == Brightness.light ? Colors.black : Colors.white)
          .withValues(alpha: 0.08);
    canvas.drawCircle(c, r * 0.78, groovePaint);
    canvas.drawCircle(c, r * 0.54, groovePaint);

    // 5. Subtle center emblem dot (evoking vinyl spindle / theme badge)
    canvas.drawCircle(
      c,
      r * 0.17,
      Paint()..color = preset.surface.withValues(alpha: 0.72),
    );
    canvas.drawCircle(
      c,
      r * 0.17,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 0.9
        ..color = primaryCol.withValues(alpha: 0.68),
    );
  }

  @override
  bool shouldRepaint(covariant _PresetOrbArtPainter oldDelegate) =>
      oldDelegate.preset.id != preset.id ||
      oldDelegate.accentOverride != accentOverride;
}

// ───────────────────────────────────────── Interactive Bottom Waveform Dial

class _WaveformPresetDial extends StatelessWidget {
  const _WaveformPresetDial({
    required this.progress,
    required this.accentColor,
    required this.scrubbing,
    required this.onScrubStart,
    required this.onScrubUpdate,
    required this.onScrubEnd,
  });

  final double progress;
  final Color accentColor;
  final bool scrubbing;
  final VoidCallback onScrubStart;
  final ValueChanged<double> onScrubUpdate;
  final VoidCallback onScrubEnd;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, c) {
        final width = math.max(1.0, c.maxWidth);
        void handleX(double dx) {
          onScrubUpdate((dx / width).clamp(0.0, 1.0));
        }

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (d) => handleX(d.localPosition.dx),
          onHorizontalDragStart: (d) {
            onScrubStart();
            handleX(d.localPosition.dx);
          },
          onHorizontalDragUpdate: (d) => handleX(d.localPosition.dx),
          onHorizontalDragEnd: (_) => onScrubEnd(),
          onHorizontalDragCancel: onScrubEnd,
          child: SizedBox(
            height: 44,
            child: CustomPaint(
              painter: _WaveformDialPainter(
                progress: progress,
                accentColor: accentColor,
                scrubbing: scrubbing,
              ),
            ),
          ),
        );
      },
    );
  }
}

class _WaveformDialPainter extends CustomPainter {
  _WaveformDialPainter({
    required this.progress,
    required this.accentColor,
    required this.scrubbing,
  });

  final double progress;
  final Color accentColor;
  final bool scrubbing;

  @override
  void paint(Canvas canvas, Size size) {
    const barCount = 54;
    final step = size.width / barCount;
    final barW = math.max(1.4, step * 0.42);
    final midY = size.height * 0.5;
    final maxHalfH = size.height * 0.36;

    for (var i = 0; i < barCount; i++) {
      final u = i / (barCount - 1);
      // Organic harmonic acoustic envelope matching the vertical waveform in pin
      final env = 0.28 +
          0.34 * (0.5 + 0.5 * math.sin(u * 19.0 + 0.7)) +
          0.26 * (0.5 + 0.5 * math.cos(u * 33.0 - 1.2)) +
          0.12 * (0.5 + 0.5 * math.sin(u * 7.5));
      final edgeTaper = (0.45 + 0.55 * math.sin(u * math.pi)).clamp(0.45, 1.0);
      final distFromFocus = (u - progress).abs();
      final focusBoost = math.exp(-math.pow(distFromFocus / 0.08, 2.0));

      final halfH =
          (maxHalfH * env * edgeTaper * (0.88 + 0.22 * focusBoost))
              .clamp(2.5, maxHalfH);
      final x = i * step + (step - barW) * 0.5;

      final Color color;
      if (distFromFocus < 0.022) {
        color = Colors.white;
      } else if (u <= progress + 0.015) {
        color = Color.lerp(
          Colors.white.withValues(alpha: 0.78),
          accentColor,
          0.38 + 0.42 * focusBoost,
        )!;
      } else {
        color = Colors.white.withValues(alpha: scrubbing ? 0.32 : 0.22);
      }

      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(x, midY - halfH, barW, halfH * 2.0),
          Radius.circular(barW * 0.5),
        ),
        Paint()..color = color,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _WaveformDialPainter oldDelegate) =>
      (oldDelegate.progress - progress).abs() > 0.002 ||
      oldDelegate.accentColor != accentColor ||
      oldDelegate.scrubbing != scrubbing;
}

// ───────────────────────────────────────── Crisp Minimal Pin Icons

class _TinySquareBadge extends StatelessWidget {
  const _TinySquareBadge({required this.icon, required this.color});

  final IconData icon;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 17,
      height: 17,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(4.5),
        border: Border.all(color: color.withValues(alpha: 0.65), width: 1.0),
      ),
      alignment: Alignment.center,
      child: Icon(icon, size: 10.5, color: color),
    );
  }
}

/// 3-node connected constellation icon (matching the top-right pin glyph).
class _ConstellationGlyph extends StatelessWidget {
  const _ConstellationGlyph({required this.size, required this.color});

  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: size,
      child: CustomPaint(painter: _ConstellationGlyphPainter(color: color)),
    );
  }
}

class _ConstellationGlyphPainter extends CustomPainter {
  _ConstellationGlyphPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.shortestSide;
    final p1 = Offset(s * 0.22, s * 0.26);
    final p2 = Offset(s * 0.78, s * 0.30);
    final p3 = Offset(s * 0.50, s * 0.78);
    final line = Paint()
      ..color = color.withValues(alpha: 0.72)
      ..strokeWidth = 1.4
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(p1, p2, line);
    canvas.drawLine(p1, p3, line);
    canvas.drawLine(p2, p3, line);
    final dot = Paint()..color = color;
    canvas.drawCircle(p1, s * 0.13, dot);
    canvas.drawCircle(p2, s * 0.13, dot);
    canvas.drawCircle(p3, s * 0.13, dot);
  }

  @override
  bool shouldRepaint(covariant _ConstellationGlyphPainter oldDelegate) =>
      oldDelegate.color != color;
}

/// Stacked 3D roulette discs icon for toggling back to Wheel mode.
class _WheelGlyph extends StatelessWidget {
  const _WheelGlyph({required this.size, required this.color});

  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: size,
      child: CustomPaint(painter: _WheelGlyphPainter(color: color)),
    );
  }
}

class _WheelGlyphPainter extends CustomPainter {
  _WheelGlyphPainter({required this.color});
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.shortestSide;
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4
      ..color = color.withValues(alpha: 0.65);
    // Top tilted ellipse
    canvas.drawOval(
      Rect.fromCenter(center: Offset(s * 0.5, s * 0.22), width: s * 0.54, height: s * 0.18),
      stroke,
    );
    // Center focused circle
    canvas.drawCircle(
      Offset(s * 0.5, s * 0.50),
      s * 0.22,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.7
        ..color = color,
    );
    // Bottom tilted ellipse
    canvas.drawOval(
      Rect.fromCenter(center: Offset(s * 0.5, s * 0.78), width: s * 0.54, height: s * 0.18),
      stroke,
    );
  }

  @override
  bool shouldRepaint(covariant _WheelGlyphPainter oldDelegate) =>
      oldDelegate.color != color;
}
