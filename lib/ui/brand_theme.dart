// shared dark-first OLED brand theme tokens for veilist (--accent: #38bdf8 sky).
// keeps chrome neutral (#09090b / #121215 / #232329 dark, paired light) with
// golden-ratio spacing and radii (phi = 1.618).

import 'package:material_ui/material_ui.dart';

class BrandTokens {
  static const darkBg = Color(0xFF09090B);
  static const darkSurface = Color(0xFF121215);
  static const darkFg = Color(0xFFECECEE);
  static const darkMuted = Color(0xFF8B8B92);
  static const darkBorder = Color(0xFF232329);
  static const darkBorderStrong = Color(0xFF3F3F48);

  static const lightBg = Color(0xFFF2F2F5);
  static const lightSurface = Color(0xFFFFFFFF);
  static const lightFg = Color(0xFF111113);
  static const lightMuted = Color(0xFF5C5C64);
  static const lightBorder = Color(0xFFE0E0E6);
  static const lightBorderStrong = Color(0xFFA0A0AA);

  static const accent = Color(0xFF38BDF8);
  static const ok = Color(0xFF4ADE80);
  static const warn = Color(0xFFFBBF24);
  static const err = Color(0xFFF87171);

  static const double spaceXs = 4.0;
  static const double spaceSm = 6.0;
  static const double spaceMd = 10.0;
  static const double spaceLg = 16.0;
  static const double spaceXl = 26.0;

  static const double radius = 14.0;
  static const double radiusSm = 9.0;
  static const double radiusBadge = 5.0;
}

/// build the OLED dark or paired light theme with [accent] (sky #38bdf8 fallback).
ThemeData buildBrandTheme({
  Color accent = BrandTokens.accent,
  Brightness brightness = Brightness.dark,
}) {
  final isDark = brightness == Brightness.dark;
  final bg = isDark ? BrandTokens.darkBg : BrandTokens.lightBg;
  final surface = isDark ? BrandTokens.darkSurface : BrandTokens.lightSurface;
  final fg = isDark ? BrandTokens.darkFg : BrandTokens.lightFg;
  final muted = isDark ? BrandTokens.darkMuted : BrandTokens.lightMuted;
  final border = isDark ? BrandTokens.darkBorder : BrandTokens.lightBorder;
  final borderStrong = isDark
      ? BrandTokens.darkBorderStrong
      : BrandTokens.lightBorderStrong;
  final onAccent = accent.computeLuminance() > 0.45
      ? BrandTokens.darkBg
      : BrandTokens.darkFg;

  final scheme = ColorScheme(
    brightness: brightness,
    primary: accent,
    onPrimary: onAccent,
    primaryContainer: surface,
    onPrimaryContainer: accent,
    secondary: fg,
    onSecondary: bg,
    error: BrandTokens.err,
    onError: BrandTokens.darkBg,
    surface: surface,
    onSurface: fg,
    surfaceContainerHighest: isDark
        ? const Color(0xFF18181D)
        : const Color(0xFFEAEAEF),
    outline: borderStrong,
    outlineVariant: border,
    onSurfaceVariant: muted,
  );

  final shape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(BrandTokens.radius),
    side: BorderSide(color: border),
  );
  final controlShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(BrandTokens.radiusSm),
  );

  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: scheme,
    scaffoldBackgroundColor: bg,
    dividerColor: border,
    splashFactory: NoSplash.splashFactory,
    appBarTheme: AppBarTheme(
      backgroundColor: bg,
      foregroundColor: fg,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      shape: Border(bottom: BorderSide(color: border)),
    ),
    cardTheme: CardThemeData(color: surface, elevation: 0, shape: shape),
    dialogTheme: DialogThemeData(
      backgroundColor: surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shape: shape,
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: surface,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      shape: RoundedRectangleBorder(
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(BrandTokens.radius),
        ),
        side: BorderSide(color: border),
      ),
    ),
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: accent,
      foregroundColor: onAccent,
      elevation: 0,
      focusElevation: 0,
      hoverElevation: 0,
      highlightElevation: 0,
      shape: controlShape,
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: surface,
      hintStyle: TextStyle(color: muted),
      contentPadding: const EdgeInsets.symmetric(
        horizontal: BrandTokens.spaceLg,
        vertical: BrandTokens.spaceMd,
      ),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(BrandTokens.radiusSm),
        borderSide: BorderSide(color: border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(BrandTokens.radiusSm),
        borderSide: BorderSide(color: border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(BrandTokens.radiusSm),
        borderSide: BorderSide(color: accent),
      ),
    ),
  );
}
