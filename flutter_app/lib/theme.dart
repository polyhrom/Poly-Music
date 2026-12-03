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

/// The app's accent: one of [accents], a custom `#rrggbb` hex, or 'system' — the
/// phone's wallpaper colours (Material You, Android 12+; older phones fall back to violet).
final themeAccent = ValueNotifier<String>('violet');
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
  final tertiary = HSLColor.fromAHSL(
    1.0,
    (hue + 24.0) % 360.0,
    (chroma * 0.64).clamp(0.0, 0.78),
    0.76,
  ).toColor();
  final onTertiary = contrastingOnColor(tertiary);
  final tertiaryContainer = HSLColor.fromAHSL(
    1.0,
    (hue + 24.0) % 360.0,
    (chroma * 0.54).clamp(0.0, 0.65),
    0.24,
  ).toColor();
  final onTertiaryContainer = HSLColor.fromAHSL(
    1.0,
    (hue + 24.0) % 360.0,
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
    pageTransitionsTheme: const PageTransitionsTheme(builders: {
      TargetPlatform.android: FadeForwardsPageTransitionsBuilder(),
    }),
    listTileTheme: ListTileThemeData(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      tileColor: scheme.surfaceContainer,
    ),
  );
}
