// Material 3 Expressive look (the concept the user approved): dark scheme from the
// violet seed, Onest, big emphasized headings, generous corner radii.
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';

import 'color_pipette.dart' show contrastingOnColor, parseHexColor;

const seed = Color(0xFF8B6CFF);

const List<String> polyFontFallback = [
  'Twemoji Country Flags',
  'Yu Gothic UI',
  'Microsoft YaHei UI',
  'Meiryo UI',
  'Segoe UI Emoji',
];

/// Persisted theme preset id (`ui_theme_preset`). `'custom'` falls back to
/// manual [themeAccent] / system Material You.
const String customThemePresetId = 'custom';
const String lavaGlassPresetId = 'lava_glass';
const String flowDarkPresetId = 'flow_dark';
const String flowLightPresetId = 'flow_light';
const String defaultThemePresetId = flowDarkPresetId;
final themePreset = ValueNotifier<String>(defaultThemePresetId);

/// True when the user selected the «Lava Graphite» Special Liquid Glass theme.
bool isLavaGlassPreset([String? id]) =>
    (id ?? themePreset.value) == lavaGlassPresetId;

/// True when «Flow Surface» (OLED #000000) is active.
bool isFlowDarkPreset([String? id]) =>
    (id ?? themePreset.value) == flowDarkPresetId;

/// True when «Flow Paper» (Light gallery #F4F3EE) is active.
bool isFlowLightPreset([String? id]) =>
    (id ?? themePreset.value) == flowLightPresetId;

/// True when either Flow Surface theme (Dark or Light) is active.
bool isFlowSurfacePreset([String? id]) =>
    isFlowDarkPreset(id) || isFlowLightPreset(id);

/// Curated full-surface dark theme preset (surface ladder + accent + crisp border).
class PolyThemePreset {
  const PolyThemePreset({
    required this.id,
    required this.name,
    required this.subtitle,
    required this.tag,
    required this.accentHex,
    required this.surface,
    required this.surfaceLowest,
    required this.surfaceLow,
    required this.surfaceContainer,
    required this.surfaceHigh,
    required this.surfaceHighest,
    required this.onSurface,
    required this.onSurfaceVariant,
    required this.outline,
    required this.outlineVariant,
    required this.primary,
    required this.onPrimary,
    required this.primaryContainer,
    required this.onPrimaryContainer,
    required this.secondary,
    required this.onSecondary,
    required this.secondaryContainer,
    required this.tertiary,
    required this.onTertiary,
    required this.tertiaryContainer,
    required this.onTertiaryContainer,
    this.flagship = false,
    this.dualAccent = false,
    this.special = false,
    this.brightness = Brightness.dark,
  });

  final String id;
  final String name;
  final String subtitle;
  final String tag;
  final String accentHex;
  final Color surface;
  final Color surfaceLowest;
  final Color surfaceLow;
  final Color surfaceContainer;
  final Color surfaceHigh;
  final Color surfaceHighest;
  final Color onSurface;
  final Color onSurfaceVariant;
  final Color outline;
  final Color outlineVariant;
  final Color primary;
  final Color onPrimary;
  final Color primaryContainer;
  final Color onPrimaryContainer;
  final Color secondary;
  final Color onSecondary;
  final Color secondaryContainer;
  final Color tertiary;
  final Color onTertiary;
  final Color tertiaryContainer;
  final Color onTertiaryContainer;
  final bool flagship;
  final bool dualAccent;
  final bool special;
  final Brightness brightness;
}

const List<PolyThemePreset> polyThemePresets = [
  PolyThemePreset(
    id: flowDarkPresetId,
    name: 'Flow Matrix',
    subtitle: 'OLED чёрный · LED-матрица',
    tag: 'По умолчанию',
    accentHex: '#00D2FF',
    surface: Color(0xFF000000),
    surfaceLowest: Color(0xFF000000),
    surfaceLow: Color(0xFF060608),
    surfaceContainer: Color(0xFF0A0A0D),
    surfaceHigh: Color(0xFF121216),
    surfaceHighest: Color(0xFF1B1B21),
    onSurface: Color(0xFFF6F6F8),
    onSurfaceVariant: Color(0xFF94949E),
    outline: Color(0xFF62626C),
    outlineVariant: Color(0xFF222228),
    primary: Color(0xFFF6F6F8),
    onPrimary: Color(0xFF050506),
    primaryContainer: Color(0xFF1C1C22),
    onPrimaryContainer: Color(0xFFF6F6F8),
    secondary: Color(0xFF00D2FF),
    onSecondary: Color(0xFF021319),
    secondaryContainer: Color(0xFF08222B),
    tertiary: Color(0xFFFF3612),
    onTertiary: Color(0xFFFFFFFF),
    tertiaryContainer: Color(0xFF3A1008),
    onTertiaryContainer: Color(0xFFFFDDD6),
    flagship: true,
    special: true,
  ),
  PolyThemePreset(
    id: flowLightPresetId,
    name: 'Flow Paper',
    subtitle: 'Светлая бумага · матрица',
    tag: 'Светлая',
    accentHex: '#0C0C0E',
    surface: Color(0xFFF4F3EE),
    surfaceLowest: Color(0xFFFAF9F6),
    surfaceLow: Color(0xFFEFECE6),
    surfaceContainer: Color(0xFFE9E6DE),
    surfaceHigh: Color(0xFFE1DDD4),
    surfaceHighest: Color(0xFFD6D2C8),
    onSurface: Color(0xFF0C0C0E),
    onSurfaceVariant: Color(0xFF5C5B60),
    outline: Color(0xFF8C8A8F),
    outlineVariant: Color(0xFFD4D0C7),
    primary: Color(0xFF0C0C0E),
    onPrimary: Color(0xFFF4F3EE),
    primaryContainer: Color(0xFFE2DFD7),
    onPrimaryContainer: Color(0xFF0C0C0E),
    secondary: Color(0xFF1242E1),
    onSecondary: Color(0xFFFFFFFF),
    secondaryContainer: Color(0xFFDCE4FA),
    tertiary: Color(0xFFF21C10),
    onTertiary: Color(0xFFFFFFFF),
    tertiaryContainer: Color(0xFFFCE0DD),
    onTertiaryContainer: Color(0xFF420805),
    special: true,
    brightness: Brightness.light,
  ),
  PolyThemePreset(
    id: 'obsidian_violet',
    name: 'Poly Obsidian',
    subtitle: 'Чёрно-фиолетовая',
    tag: 'Классика',
    accentHex: '#9B7BFF',
    surface: Color(0xFF07070B),
    surfaceLowest: Color(0xFF040407),
    surfaceLow: Color(0xFF0E0E15),
    surfaceContainer: Color(0xFF14141F),
    surfaceHigh: Color(0xFF1C1B2A),
    surfaceHighest: Color(0xFF262438),
    onSurface: Color(0xFFF3F2F8),
    onSurfaceVariant: Color(0xFFA39FB8),
    outline: Color(0xFF6F6A85),
    outlineVariant: Color(0xFF312E45),
    primary: Color(0xFF9B7BFF),
    onPrimary: Color(0xFF0D081C),
    primaryContainer: Color(0xFF281E4C),
    onPrimaryContainer: Color(0xFFE9E0FF),
    secondary: Color(0xFFC5B6FF),
    onSecondary: Color(0xFF150E2E),
    secondaryContainer: Color(0xFF201A38),
    tertiary: Color(0xFFB388FF),
    onTertiary: Color(0xFF140A29),
    tertiaryContainer: Color(0xFF2B1C4A),
    onTertiaryContainer: Color(0xFFEDE4FF),
  ),
  PolyThemePreset(
    id: 'obsidian_gold',
    name: 'Poly Vinyl Gold',
    subtitle: 'Чёрно-жёлтый винил',
    tag: 'Золото',
    accentHex: '#F5C438',
    surface: Color(0xFF070708),
    surfaceLowest: Color(0xFF040405),
    surfaceLow: Color(0xFF0F0F11),
    surfaceContainer: Color(0xFF151518),
    surfaceHigh: Color(0xFF1E1D21),
    surfaceHighest: Color(0xFF28262B),
    onSurface: Color(0xFFF5F4F0),
    onSurfaceVariant: Color(0xFFA6A39A),
    outline: Color(0xFF767369),
    outlineVariant: Color(0xFF3A3528),
    primary: Color(0xFFF5C438),
    onPrimary: Color(0xFF0E0B03),
    primaryContainer: Color(0xFF382C0C),
    onPrimaryContainer: Color(0xFFFFEBA8),
    secondary: Color(0xFFE6CF8A),
    onSecondary: Color(0xFF1A1405),
    secondaryContainer: Color(0xFF292415),
    tertiary: Color(0xFFFFB547),
    onTertiary: Color(0xFF1F1303),
    tertiaryContainer: Color(0xFF3B280E),
    onTertiaryContainer: Color(0xFFFFE5BD),
  ),
  PolyThemePreset(
    id: 'amoled_mono',
    name: 'Poly Noir OLED',
    subtitle: 'Чёрный · белый · красный',
    tag: 'OLED',
    accentHex: '#F2F2F5',
    surface: Color(0xFF000000),
    surfaceLowest: Color(0xFF000000),
    surfaceLow: Color(0xFF0A0A0C),
    surfaceContainer: Color(0xFF121215),
    surfaceHigh: Color(0xFF1A1A1F),
    surfaceHighest: Color(0xFF24242B),
    onSurface: Color(0xFFF5F5F7),
    onSurfaceVariant: Color(0xFF9C9CA6),
    outline: Color(0xFF6B6B74),
    outlineVariant: Color(0xFF2C2A30),
    primary: Color(0xFFF2F2F5),
    onPrimary: Color(0xFF0A0A0C),
    primaryContainer: Color(0xFF24242A),
    onPrimaryContainer: Color(0xFFF5F5F7),
    secondary: Color(0xFFC8C8D0),
    onSecondary: Color(0xFF101014),
    secondaryContainer: Color(0xFF1E1E24),
    tertiary: Color(0xFFFF3648),
    onTertiary: Color(0xFFFFFFFF),
    tertiaryContainer: Color(0xFF470E16),
    onTertiaryContainer: Color(0xFFFFD8DC),
    dualAccent: true,
  ),
  PolyThemePreset(
    id: 'studio_graphite',
    name: 'Studio Graphite',
    subtitle: 'Тёплый матовый графит',
    tag: 'Студия',
    accentHex: '#DDD2B4',
    surface: Color(0xFF111211),
    surfaceLowest: Color(0xFF0B0C0B),
    surfaceLow: Color(0xFF171917),
    surfaceContainer: Color(0xFF1E201E),
    surfaceHigh: Color(0xFF262926),
    surfaceHighest: Color(0xFF303430),
    onSurface: Color(0xFFEFECE6),
    onSurfaceVariant: Color(0xFFA6A39A),
    outline: Color(0xFF76746C),
    outlineVariant: Color(0xFF393B36),
    primary: Color(0xFFDDD2B4),
    onPrimary: Color(0xFF15130E),
    primaryContainer: Color(0xFF333025),
    onPrimaryContainer: Color(0xFFF5EFE0),
    secondary: Color(0xFFC4BEA8),
    onSecondary: Color(0xFF171611),
    secondaryContainer: Color(0xFF282822),
    tertiary: Color(0xFFB4C4B0),
    onTertiary: Color(0xFF111810),
    tertiaryContainer: Color(0xFF232C22),
    onTertiaryContainer: Color(0xFFE4F0E1),
  ),
  PolyThemePreset(
    id: 'midnight_cyber',
    name: 'Midnight Neon',
    subtitle: 'Сине-чёрный неон',
    tag: 'Неон',
    accentHex: '#56B4FF',
    surface: Color(0xFF060913),
    surfaceLowest: Color(0xFF03050C),
    surfaceLow: Color(0xFF0C1222),
    surfaceContainer: Color(0xFF121A30),
    surfaceHigh: Color(0xFF192440),
    surfaceHighest: Color(0xFF223054),
    onSurface: Color(0xFFEEF4FF),
    onSurfaceVariant: Color(0xFF93A7C9),
    outline: Color(0xFF607499),
    outlineVariant: Color(0xFF263557),
    primary: Color(0xFF56B4FF),
    onPrimary: Color(0xFF041426),
    primaryContainer: Color(0xFF123054),
    onPrimaryContainer: Color(0xFFD9EEFF),
    secondary: Color(0xFF94C9FF),
    onSecondary: Color(0xFF071A30),
    secondaryContainer: Color(0xFF162845),
    tertiary: Color(0xFF7B8BFF),
    onTertiary: Color(0xFF090E2E),
    tertiaryContainer: Color(0xFF1E2659),
    onTertiaryContainer: Color(0xFFE2E6FF),
  ),
  PolyThemePreset(
    id: 'crimson_vinyl',
    name: 'Crimson Vinyl',
    subtitle: 'Угольно-алый винил',
    tag: 'Алый',
    accentHex: '#FF5263',
    surface: Color(0xFF090608),
    surfaceLowest: Color(0xFF050304),
    surfaceLow: Color(0xFF120D10),
    surfaceContainer: Color(0xFF191216),
    surfaceHigh: Color(0xFF23181E),
    surfaceHighest: Color(0xFF2E2028),
    onSurface: Color(0xFFF6EEF0),
    onSurfaceVariant: Color(0xFFB39EA4),
    outline: Color(0xFF826C73),
    outlineVariant: Color(0xFF422A32),
    primary: Color(0xFFFF5263),
    onPrimary: Color(0xFF1C0407),
    primaryContainer: Color(0xFF4A151E),
    onPrimaryContainer: Color(0xFFFFDCE0),
    secondary: Color(0xFFFF98A2),
    onSecondary: Color(0xFF29090E),
    secondaryContainer: Color(0xFF33181E),
    tertiary: Color(0xFFFF6B8B),
    onTertiary: Color(0xFF24040E),
    tertiaryContainer: Color(0xFF471224),
    onTertiaryContainer: Color(0xFFFFDCE6),
  ),
  PolyThemePreset(
    id: lavaGlassPresetId,
    name: 'Lava Graphite',
    subtitle: 'Зернистый графит · лава-лампа',
    tag: 'Спец-тема',
    accentHex: '#FF7A38',
    surface: Color(0xFF020304),
    surfaceLowest: Color(0xFF000000),
    surfaceLow: Color(0xFF07080B),
    surfaceContainer: Color(0xFF0C0E12),
    surfaceHigh: Color(0xFF12151B),
    surfaceHighest: Color(0xFF1A1E26),
    onSurface: Color(0xFFFFFFFF),
    onSurfaceVariant: Color(0xFFA5ACB8),
    outline: Color(0xFF6E7480),
    outlineVariant: Color(0xFF20242D),
    primary: Color(0xFFFF7A38),
    onPrimary: Color(0xFF0B0705),
    primaryContainer: Color(0xFF361A0D),
    onPrimaryContainer: Color(0xFFFFE8D6),
    secondary: Color(0xFFD0D5DF),
    onSecondary: Color(0xFF0C0E12),
    secondaryContainer: Color(0xFF171A21),
    tertiary: Color(0xFF5CC8EE),
    onTertiary: Color(0xFF041420),
    tertiaryContainer: Color(0xFF0F2536),
    onTertiaryContainer: Color(0xFFD9F3FF),
    special: true,
  ),
];

PolyThemePreset? presetById(String? id) {
  if (id == null || id.isEmpty || id == customThemePresetId) return null;
  for (final p in polyThemePresets) {
    if (p.id == id) return p;
  }
  return null;
}

PolyThemePreset? activeThemePreset() => presetById(themePreset.value);

/// Resolves whether [accentId] intentionally overrides [p]'s native signature
/// color. Returns `null` when [p] should render in its original palette.
Color? resolvePresetAccentOverride(
  PolyThemePreset p,
  String accentId, {
  Color? wallpaperSeedColor,
}) {
  if (isFlowSurfacePreset(p.id)) return null;
  final trimmed = accentId.trim();
  if (trimmed.isEmpty) return null;
  if (trimmed == 'system') return wallpaperSeedColor;
  if (trimmed.toLowerCase() == p.accentHex.toLowerCase()) return null;
  if (p.id == 'obsidian_violet' && trimmed == 'violet') return null;
  final resolved = accents[trimmed] ?? parseHexColor(trimmed);
  if (resolved == null) return null;
  if (resolved.toARGB32() == p.primary.toARGB32()) return null;
  return resolved.withValues(alpha: 1.0);
}

/// Active custom color override applied on top of the selected [themePreset],
/// or `null` when the preset is using its native signature palette.
Color? activePresetAccentOverride() {
  final p = activeThemePreset();
  if (p == null) return null;
  return resolvePresetAccentOverride(
    p,
    themeAccent.value,
    wallpaperSeedColor: wallpaperSeed,
  );
}

/// Active custom plasma tint color when `Lava Graphite` is tinted by the user,
/// or `null` for the signature burnt-amber + ice-teal lava lamp palette.
Color? activeLavaTintColor() =>
    isLavaGlassPreset() ? activePresetAccentOverride() : null;

/// Computes a harmonious companion hue without drifting red/crimson hues
/// (`hue <= 16°` or `hue >= 340°`) into orange.
double harmonizedCompanionHue(double hue, [double shift = 22.0]) {
  final h = ((hue % 360.0) + 360.0) % 360.0;
  if (h <= 16.0 || h >= 340.0) {
    return (h - shift + 360.0) % 360.0;
  }
  return (h + shift) % 360.0;
}

/// True when the active preset intentionally pairs a contrasting [ColorScheme.tertiary]
/// accent (e.g. studio crimson in Poly Noir OLED) alongside its [ColorScheme.primary].
/// Automatically yields when the user picks a custom color tint for the theme.
bool isDualAccentPreset() {
  final p = activeThemePreset();
  if (p == null || !p.dualAccent) return false;
  return activePresetAccentOverride() == null;
}

ThemeData buildPresetTheme(PolyThemePreset p, {Color? accentOverride}) {
  if (accentOverride == null) {
    final baseScheme = ColorScheme.fromSeed(
      seedColor: p.primary,
      brightness: p.brightness,
      dynamicSchemeVariant: DynamicSchemeVariant.fidelity,
    );
    return themeFrom(
      baseScheme.copyWith(
        primary: p.primary,
        onPrimary: p.onPrimary,
        primaryContainer: p.primaryContainer,
        onPrimaryContainer: p.onPrimaryContainer,
        inversePrimary: p.primaryContainer,
        surfaceTint: p.primary,
        secondary: p.secondary,
        onSecondary: p.onSecondary,
        secondaryContainer: p.secondaryContainer,
        onSecondaryContainer: p.onPrimaryContainer,
        tertiary: p.tertiary,
        onTertiary: p.onTertiary,
        tertiaryContainer: p.tertiaryContainer,
        onTertiaryContainer: p.onTertiaryContainer,
        surface: p.surface,
        surfaceContainerLowest: p.surfaceLowest,
        surfaceContainerLow: p.surfaceLow,
        surfaceContainer: p.surfaceContainer,
        surfaceContainerHigh: p.surfaceHigh,
        surfaceContainerHighest: p.surfaceHighest,
        onSurface: p.onSurface,
        onSurfaceVariant: p.onSurfaceVariant,
        outline: p.outline,
        outlineVariant: p.outlineVariant,
      ),
    );
  }

  // Color-grade the ACTIVE preset while preserving its exact surface architecture
  // (OLED pitch black, obsidian dark, warm studio graphite, or Lava Graphite).
  final opaque = accentOverride.withValues(alpha: 1.0);
  final hsv = HSVColor.fromColor(opaque);
  final hsl = HSLColor.fromColor(opaque);
  final chroma = (hsv.saturation * hsv.value).clamp(0.0, 1.0);
  final effectivePrimary =
      hsl.lightness < 0.22 ? hsl.withLightness(0.26).toColor() : opaque;
  final onPrimary = contrastingOnColor(effectivePrimary);
  final hue = hsv.hue;
  final primaryContainer = HSLColor.fromAHSL(
    1.0,
    hue,
    (chroma * 0.76).clamp(0.0, 0.80),
    p.special ? 0.17 : 0.22,
  ).toColor();
  final onPrimaryContainer = HSLColor.fromAHSL(
    1.0,
    hue,
    (chroma * 0.90).clamp(0.0, 1.0),
    0.92,
  ).toColor();
  final secondary = p.special
      ? p.secondary
      : HSLColor.fromAHSL(
          1.0,
          hue,
          (chroma * 0.54).clamp(0.0, 0.65),
          0.76,
        ).toColor();
  final onSecondary = p.special ? p.onSecondary : contrastingOnColor(secondary);
  final secondaryContainer = p.special
      ? p.secondaryContainer
      : HSLColor.fromAHSL(
          1.0,
          hue,
          (chroma * 0.48).clamp(0.0, 0.58),
          0.20,
        ).toColor();
  final tertiaryHue = harmonizedCompanionHue(hue, 22.0);
  final tertiary = HSLColor.fromAHSL(
    1.0,
    tertiaryHue,
    (chroma * 0.68).clamp(0.0, 0.80),
    0.72,
  ).toColor();
  final onTertiary = contrastingOnColor(tertiary);
  final tertiaryContainer = HSLColor.fromAHSL(
    1.0,
    tertiaryHue,
    (chroma * 0.56).clamp(0.0, 0.66),
    0.20,
  ).toColor();
  final onTertiaryContainer = HSLColor.fromAHSL(
    1.0,
    tertiaryHue,
    (chroma * 0.86).clamp(0.0, 1.0),
    0.92,
  ).toColor();
  final tintedOutlineVariant = (p.special || p.id == 'amoled_mono')
      ? p.outlineVariant
      : Color.lerp(p.outlineVariant, primaryContainer, 0.42) ?? p.outlineVariant;

  final baseScheme = ColorScheme.fromSeed(
    seedColor: effectivePrimary,
    brightness: p.brightness,
    dynamicSchemeVariant: DynamicSchemeVariant.fidelity,
  );
  return themeFrom(
    baseScheme.copyWith(
      primary: effectivePrimary,
      onPrimary: onPrimary,
      primaryContainer: primaryContainer,
      onPrimaryContainer: onPrimaryContainer,
      inversePrimary: primaryContainer,
      surfaceTint: effectivePrimary,
      secondary: secondary,
      onSecondary: onSecondary,
      secondaryContainer: secondaryContainer,
      onSecondaryContainer: onPrimaryContainer,
      tertiary: tertiary,
      onTertiary: onTertiary,
      tertiaryContainer: tertiaryContainer,
      onTertiaryContainer: onTertiaryContainer,
      surface: p.surface,
      surfaceContainerLowest: p.surfaceLowest,
      surfaceContainerLow: p.surfaceLow,
      surfaceContainer: p.surfaceContainer,
      surfaceContainerHigh: p.surfaceHigh,
      surfaceContainerHighest: p.surfaceHighest,
      onSurface: p.onSurface,
      onSurfaceVariant: p.onSurfaceVariant,
      outline: p.outline,
      outlineVariant: tintedOutlineVariant,
    ),
  );
}

/// Resolves the active [ThemeData] from [presetId], tinting the selected preset
/// with [accentId] when customized, or falling back to standalone custom /
/// Android Material You wallpaper theme when [presetId] is `'custom'`.
ThemeData resolveAppTheme({
  required String presetId,
  required String accentId,
  Color? wallpaperSeedColor,
}) {
  final preset = presetById(presetId);
  if (preset != null) {
    final override = resolvePresetAccentOverride(
      preset,
      accentId,
      wallpaperSeedColor: wallpaperSeedColor,
    );
    return buildPresetTheme(preset, accentOverride: override);
  }
  if (accentId == 'system' && wallpaperSeedColor != null) {
    return wallpaperTheme(wallpaperSeedColor);
  }
  return polyTheme(resolveAccentColor(accentId));
}

/// The app's accent: one of [accents], a custom `#rrggbb` hex, or 'system' — the
/// phone's wallpaper colours (Material You, Android 12+; older phones fall back to violet).
final themeAccent = ValueNotifier<String>('#00D2FF');
/// Whether the phone hands out its wallpaper palette at all (checked at start); the
/// «system» choice is only offered when it does.
final wallpaperColors = ValueNotifier<bool>(false);
/// The wallpaper's key colour (the phone's own Material You seed), when there is one.
Color? wallpaperSeed;

/// The phone's scheme: its wallpaper seed through the same «tonal spot» rule Android uses.
ThemeData wallpaperTheme(Color seedColor) => themeFrom(ColorScheme.fromSeed(seedColor: seedColor, brightness: Brightness.dark));
const accents = {
  'violet': seed,
  'indigo': Color(0xFF6366F1),
  'blue': Color(0xFF4F8DFF),
  'sky': Color(0xFF38BDF8),
  'teal': Color(0xFF2EC4B6),
  'green': Color(0xFF3FBF7F),
  'lime': Color(0xFF84CC16),
  'amber': Color(0xFFF59E0B),
  'orange': Color(0xFFFF8A3D),
  'crimson': Color(0xFFEF4444),
  'pink': Color(0xFFFF5C9A),
  'magenta': Color(0xFFD946EF),
};

Color resolveAccentColor(String id) => accents[id] ?? parseHexColor(id) ?? seed;

ThemeData polyTheme([Color seedColor = seed]) {
  if (seedColor.toARGB32() == seed.toARGB32()) {
    return themeFrom(ColorScheme.fromSeed(
      seedColor: seedColor,
      brightness: Brightness.dark,
      dynamicSchemeVariant: DynamicSchemeVariant.vibrant,
    ));
  }
  final baseScheme = ColorScheme.fromSeed(
    seedColor: seedColor,
    brightness: Brightness.dark,
    dynamicSchemeVariant: DynamicSchemeVariant.fidelity,
  );
  final opaque = seedColor.withValues(alpha: 1.0);
  final hsv = HSVColor.fromColor(opaque);
  final hsl = HSLColor.fromColor(opaque);
  final chroma = (hsv.saturation * hsv.value).clamp(0.0, 1.0);
  final effectivePrimary =
      hsl.lightness < 0.20 ? hsl.withLightness(0.22).toColor() : opaque;
  final onPrimary = contrastingOnColor(effectivePrimary);
  final hue = hsv.hue;
  final primaryContainer = HSLColor.fromAHSL(
    1.0,
    hue,
    (chroma * 0.74).clamp(0.0, 0.78),
    0.25,
  ).toColor();
  final onPrimaryContainer = HSLColor.fromAHSL(
    1.0,
    hue,
    (chroma * 0.90).clamp(0.0, 1.0),
    0.92,
  ).toColor();
  final secondary = HSLColor.fromAHSL(
    1.0,
    hue,
    (chroma * 0.56).clamp(0.0, 0.65),
    0.76,
  ).toColor();
  final onSecondary = contrastingOnColor(secondary);
  final secondaryContainer = HSLColor.fromAHSL(
    1.0,
    hue,
    (chroma * 0.52).clamp(0.0, 0.62),
    0.23,
  ).toColor();
  final tertiaryHue = harmonizedCompanionHue(hue, 24.0);
  final tertiary = HSLColor.fromAHSL(
    1.0,
    tertiaryHue,
    (chroma * 0.64).clamp(0.0, 0.78),
    0.76,
  ).toColor();
  final onTertiary = contrastingOnColor(tertiary);
  final tertiaryContainer = HSLColor.fromAHSL(
    1.0,
    tertiaryHue,
    (chroma * 0.54).clamp(0.0, 0.65),
    0.24,
  ).toColor();
  final onTertiaryContainer = HSLColor.fromAHSL(
    1.0,
    tertiaryHue,
    (chroma * 0.86).clamp(0.0, 1.0),
    0.92,
  ).toColor();
  final tintScale = 0.35 + 0.65 * chroma;
  Color tint(Color bg, double a) => Color.alphaBlend(
    effectivePrimary.withValues(alpha: (a * tintScale).clamp(0.0, 1.0)),
    bg,
  );
  return themeFrom(baseScheme.copyWith(
    primary: effectivePrimary,
    onPrimary: onPrimary,
    primaryContainer: primaryContainer,
    onPrimaryContainer: onPrimaryContainer,
    inversePrimary: primaryContainer,
    surfaceTint: effectivePrimary,
    secondary: secondary,
    onSecondary: onSecondary,
    secondaryContainer: secondaryContainer,
    onSecondaryContainer: onPrimaryContainer,
    tertiary: tertiary,
    onTertiary: onTertiary,
    tertiaryContainer: tertiaryContainer,
    onTertiaryContainer: onTertiaryContainer,
    surface: tint(const Color(0xFF141414), 0.04),
    surfaceContainerLowest: tint(const Color(0xFF0F0F0F), 0.03),
    surfaceContainerLow: tint(const Color(0xFF191919), 0.05),
    surfaceContainer: tint(const Color(0xFF1E1E1E), 0.07),
    surfaceContainerHigh: tint(const Color(0xFF262626), 0.09),
    surfaceContainerHighest: tint(const Color(0xFF303030), 0.11),
    onSurface: const Color(0xFFEAEAEF),
    onSurfaceVariant: const Color(0xFFC7C7CF),
    outline: const Color(0xFF91919A),
    outlineVariant: tint(const Color(0xFF454545), 0.14),
  ));
}

/// The look around any dark [scheme] — the accent's, or the phone's own (Material You).
ThemeData themeFrom(ColorScheme scheme) {
  final base = ThemeData(useMaterial3: true, colorScheme: scheme, fontFamily: 'Onest');
  TextStyle? withFallback(TextStyle? s) => s?.copyWith(fontFamilyFallback: polyFontFallback);
  final fbTextTheme = base.textTheme.copyWith(
    displayLarge: withFallback(base.textTheme.displayLarge),
    displayMedium: withFallback(base.textTheme.displayMedium),
    displaySmall: withFallback(base.textTheme.displaySmall),
    headlineLarge: base.textTheme.headlineLarge?.copyWith(fontWeight: FontWeight.w800, letterSpacing: -0.6, fontFamilyFallback: polyFontFallback),
    headlineMedium: withFallback(base.textTheme.headlineMedium),
    headlineSmall: base.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.w700, letterSpacing: -0.3, fontFamilyFallback: polyFontFallback),
    titleLarge: base.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w800, fontFamilyFallback: polyFontFallback),
    titleMedium: withFallback(base.textTheme.titleMedium),
    titleSmall: withFallback(base.textTheme.titleSmall),
    bodyLarge: withFallback(base.textTheme.bodyLarge),
    bodyMedium: withFallback(base.textTheme.bodyMedium),
    bodySmall: withFallback(base.textTheme.bodySmall),
    labelLarge: withFallback(base.textTheme.labelLarge),
    labelMedium: withFallback(base.textTheme.labelMedium),
    labelSmall: withFallback(base.textTheme.labelSmall),
  );
  final isDesktop = !kIsWeb &&
      (Platform.isWindows || Platform.isLinux || Platform.isMacOS);
  return base.copyWith(
    splashFactory: isDesktop ? NoSplash.splashFactory : base.splashFactory,
    scaffoldBackgroundColor: scheme.surface,
    textTheme: fbTextTheme,
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: scheme.surfaceContainerLow,
      indicatorColor: scheme.primary,
      iconTheme: WidgetStateProperty.resolveWith(
        (s) => IconThemeData(color: s.contains(WidgetState.selected) ? scheme.onPrimary : scheme.onSurfaceVariant),
      ),
      labelTextStyle: WidgetStateProperty.all(const TextStyle(fontWeight: FontWeight.w700, fontSize: 12)),
    ),
    searchBarTheme: SearchBarThemeData(
      backgroundColor: WidgetStateProperty.all(scheme.surfaceContainerHigh),
      elevation: WidgetStateProperty.all(0),
      constraints: const BoxConstraints(minHeight: 60),
      shape: WidgetStateProperty.all(const StadiumBorder()),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      backgroundColor: scheme.surfaceContainerHighest,
      contentTextStyle: TextStyle(color: scheme.onSurface, fontFamily: 'Onest', fontFamilyFallback: polyFontFallback, fontSize: 14),
      actionTextColor: scheme.primary,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      elevation: 6,
    ),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 650),
      showDuration: const Duration(milliseconds: 1800),
      preferBelow: true,
      verticalOffset: 14,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: scheme.brightness == Brightness.light
            ? const Color(0xF2EFECE6)
            : const Color(0xEC101218),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: scheme.brightness == Brightness.light
              ? Colors.black.withValues(alpha: 0.12)
              : Colors.white.withValues(alpha: 0.10),
          width: 0.85,
        ),
        boxShadow: [
          BoxShadow(
            color: scheme.brightness == Brightness.light
                ? const Color(0x22000000)
                : const Color(0x66000000),
            blurRadius: 14,
            offset: const Offset(0, 4),
          ),
        ],
      ),
      textStyle: TextStyle(
        color: scheme.brightness == Brightness.light
            ? const Color(0xFF0C0C0E)
            : const Color(0xFFF2F3F7),
        fontSize: 12,
        fontWeight: FontWeight.w600,
        fontFamily: 'Onest',
        fontFamilyFallback: polyFontFallback,
        height: 1.2,
      ),
    ),
    pageTransitionsTheme: const PageTransitionsTheme(builders: {
      TargetPlatform.android: FadeForwardsPageTransitionsBuilder(),
    }),
    listTileTheme: ListTileThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      tileColor: scheme.surfaceContainer,
    ),
  );
}
