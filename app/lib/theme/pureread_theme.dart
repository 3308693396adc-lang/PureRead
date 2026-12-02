import 'package:flutter/material.dart';

/// PureRead Optical Liquid Glass palette (Cool Crystal Light & Obsidian Aurora Dark).
/// High-clarity specular glass surfaces with zero murky frosted fog.
@immutable
class PureReadPalette extends ThemeExtension<PureReadPalette> {
  const PureReadPalette({
    required this.canvas,
    required this.surface,
    required this.surfaceSubtle,
    required this.surfaceElevated,
    required this.border,
    required this.borderStrong,
    required this.ink,
    required this.inkSecondary,
    required this.inkMuted,
    required this.accent,
    required this.accentSoft,
    required this.amberHighlight,
    required this.amberBorder,
    required this.amberInk,
    required this.verifiedBg,
    required this.verifiedInk,
    required this.reviewBg,
    required this.reviewInk,
    required this.dueBg,
    required this.dueInk,
    required this.dangerBg,
    required this.dangerInk,
    required this.glassFill,
    required this.glassRimCool,
    required this.glassShadow,
    required this.ambientA,
    required this.ambientB,
    required this.ambientC,
  });

  final Color canvas;
  final Color surface;
  final Color surfaceSubtle;
  final Color surfaceElevated;
  final Color border;
  final Color borderStrong;
  final Color ink;
  final Color inkSecondary;
  final Color inkMuted;
  final Color accent;
  final Color accentSoft;
  final Color amberHighlight;
  final Color amberBorder;
  final Color amberInk;
  final Color verifiedBg;
  final Color verifiedInk;
  final Color reviewBg;
  final Color reviewInk;
  final Color dueBg;
  final Color dueInk;
  final Color dangerBg;
  final Color dangerInk;
  final Color glassFill;
  final Color glassRimCool;
  final Color glassShadow;
  final Color ambientA;
  final Color ambientB;
  final Color ambientC;

  static const PureReadPalette light = PureReadPalette(
    canvas: Color(0xFFF1F5FB),
    surface: Color(0xFFFFFFFF),
    surfaceSubtle: Color(0xFFEBF0F7),
    surfaceElevated: Color(0xFFFFFFFF),
    border: Color(0xFFDDE4EE),
    borderStrong: Color(0xFFC5D0DF),
    ink: Color(0xFF0F172A),
    inkSecondary: Color(0xFF334155),
    inkMuted: Color(0xFF64748B),
    accent: Color(0xFF0F172A),
    accentSoft: Color(0xFFE2E8F0),
    amberHighlight: Color(0x52F59E0B),
    amberBorder: Color(0xFFD97706),
    amberInk: Color(0xFF92400E),
    verifiedBg: Color(0xFFECFDF5),
    verifiedInk: Color(0xFF059669),
    reviewBg: Color(0xFFFFFBEB),
    reviewInk: Color(0xFF92400E),
    dueBg: Color(0xFFFEF2F2),
    dueInk: Color(0xFF991B1B),
    dangerBg: Color(0xFFFEF2F2),
    dangerInk: Color(0xFFDC2626),
    glassFill: Color(0xB8FFFFFF),
    glassRimCool: Color(0xFF93C5FD),
    glassShadow: Color(0xFF0F172A),
    ambientA: Color(0xFFC7E2FF),
    ambientB: Color(0xFFDBD6FF),
    ambientC: Color(0xFFC2F0EC),
  );

  static const PureReadPalette dark = PureReadPalette(
    canvas: Color(0xFF080B12),
    surface: Color(0xFF131823),
    surfaceSubtle: Color(0xFF1B2230),
    surfaceElevated: Color(0xFF1F2737),
    border: Color(0xFF263042),
    borderStrong: Color(0xFF36435A),
    ink: Color(0xFFF1F5F9),
    inkSecondary: Color(0xFFCBD5E1),
    inkMuted: Color(0xFF94A3B8),
    accent: Color(0xFFF8FAFC),
    accentSoft: Color(0xFF222B3C),
    amberHighlight: Color(0x47FBBF24),
    amberBorder: Color(0xFFF59E0B),
    amberInk: Color(0xFFFDE68A),
    verifiedBg: Color(0xFF064E3B),
    verifiedInk: Color(0xFF34D399),
    reviewBg: Color(0xFF451A03),
    reviewInk: Color(0xFFFDE68A),
    dueBg: Color(0xFF450A0A),
    dueInk: Color(0xFFFECACA),
    dangerBg: Color(0xFF450A0A),
    dangerInk: Color(0xFFFCA5A5),
    glassFill: Color(0x8A141C2B),
    glassRimCool: Color(0xFF60A5FA),
    glassShadow: Color(0xFF000000),
    ambientA: Color(0xFF1D4ED8),
    ambientB: Color(0xFF4F46E5),
    ambientC: Color(0xFF0891B2),
  );

  static PureReadPalette of(BuildContext context) {
    return Theme.of(context).extension<PureReadPalette>() ?? light;
  }

  @override
  PureReadPalette copyWith({
    Color? canvas,
    Color? surface,
    Color? surfaceSubtle,
    Color? surfaceElevated,
    Color? border,
    Color? borderStrong,
    Color? ink,
    Color? inkSecondary,
    Color? inkMuted,
    Color? accent,
    Color? accentSoft,
    Color? amberHighlight,
    Color? amberBorder,
    Color? amberInk,
    Color? verifiedBg,
    Color? verifiedInk,
    Color? reviewBg,
    Color? reviewInk,
    Color? dueBg,
    Color? dueInk,
    Color? dangerBg,
    Color? dangerInk,
    Color? glassFill,
    Color? glassRimCool,
    Color? glassShadow,
    Color? ambientA,
    Color? ambientB,
    Color? ambientC,
  }) {
    return PureReadPalette(
      canvas: canvas ?? this.canvas,
      surface: surface ?? this.surface,
      surfaceSubtle: surfaceSubtle ?? this.surfaceSubtle,
      surfaceElevated: surfaceElevated ?? this.surfaceElevated,
      border: border ?? this.border,
      borderStrong: borderStrong ?? this.borderStrong,
      ink: ink ?? this.ink,
      inkSecondary: inkSecondary ?? this.inkSecondary,
      inkMuted: inkMuted ?? this.inkMuted,
      accent: accent ?? this.accent,
      accentSoft: accentSoft ?? this.accentSoft,
      amberHighlight: amberHighlight ?? this.amberHighlight,
      amberBorder: amberBorder ?? this.amberBorder,
      amberInk: amberInk ?? this.amberInk,
      verifiedBg: verifiedBg ?? this.verifiedBg,
      verifiedInk: verifiedInk ?? this.verifiedInk,
      reviewBg: reviewBg ?? this.reviewBg,
      reviewInk: reviewInk ?? this.reviewInk,
      dueBg: dueBg ?? this.dueBg,
      dueInk: dueInk ?? this.dueInk,
      dangerBg: dangerBg ?? this.dangerBg,
      dangerInk: dangerInk ?? this.dangerInk,
      glassFill: glassFill ?? this.glassFill,
      glassRimCool: glassRimCool ?? this.glassRimCool,
      glassShadow: glassShadow ?? this.glassShadow,
      ambientA: ambientA ?? this.ambientA,
      ambientB: ambientB ?? this.ambientB,
      ambientC: ambientC ?? this.ambientC,
    );
  }

  @override
  PureReadPalette lerp(ThemeExtension<PureReadPalette>? other, double t) {
    if (other is! PureReadPalette) return this;
    return PureReadPalette(
      canvas: Color.lerp(canvas, other.canvas, t)!,
      surface: Color.lerp(surface, other.surface, t)!,
      surfaceSubtle: Color.lerp(surfaceSubtle, other.surfaceSubtle, t)!,
      surfaceElevated: Color.lerp(surfaceElevated, other.surfaceElevated, t)!,
      border: Color.lerp(border, other.border, t)!,
      borderStrong: Color.lerp(borderStrong, other.borderStrong, t)!,
      ink: Color.lerp(ink, other.ink, t)!,
      inkSecondary: Color.lerp(inkSecondary, other.inkSecondary, t)!,
      inkMuted: Color.lerp(inkMuted, other.inkMuted, t)!,
      accent: Color.lerp(accent, other.accent, t)!,
      accentSoft: Color.lerp(accentSoft, other.accentSoft, t)!,
      amberHighlight: Color.lerp(amberHighlight, other.amberHighlight, t)!,
      amberBorder: Color.lerp(amberBorder, other.amberBorder, t)!,
      amberInk: Color.lerp(amberInk, other.amberInk, t)!,
      verifiedBg: Color.lerp(verifiedBg, other.verifiedBg, t)!,
      verifiedInk: Color.lerp(verifiedInk, other.verifiedInk, t)!,
      reviewBg: Color.lerp(reviewBg, other.reviewBg, t)!,
      reviewInk: Color.lerp(reviewInk, other.reviewInk, t)!,
      dueBg: Color.lerp(dueBg, other.dueBg, t)!,
      dueInk: Color.lerp(dueInk, other.dueInk, t)!,
      dangerBg: Color.lerp(dangerBg, other.dangerBg, t)!,
      dangerInk: Color.lerp(dangerInk, other.dangerInk, t)!,
      glassFill: Color.lerp(glassFill, other.glassFill, t)!,
      glassRimCool: Color.lerp(glassRimCool, other.glassRimCool, t)!,
      glassShadow: Color.lerp(glassShadow, other.glassShadow, t)!,
      ambientA: Color.lerp(ambientA, other.ambientA, t)!,
      ambientB: Color.lerp(ambientB, other.ambientB, t)!,
      ambientC: Color.lerp(ambientC, other.ambientC, t)!,
    );
  }
}

ThemeData buildPureReadTheme(Brightness brightness) {
  final isDark = brightness == Brightness.dark;
  final palette = isDark ? PureReadPalette.dark : PureReadPalette.light;
  final colorScheme = ColorScheme(
    brightness: brightness,
    primary: palette.accent,
    onPrimary: isDark ? const Color(0xFF080B12) : const Color(0xFFFFFFFF),
    secondary: palette.inkSecondary,
    onSecondary: palette.surface,
    error: palette.dangerInk,
    onError: Colors.white,
    surface: palette.surface,
    onSurface: palette.ink,
    outline: palette.border,
    surfaceContainerHighest: palette.surfaceSubtle,
  );

  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: colorScheme,
    scaffoldBackgroundColor: palette.canvas,
    canvasColor: palette.canvas,
    dividerColor: palette.border,
    extensions: [palette],
    fontFamilyFallback: const [
      'Microsoft YaHei UI',
      'PingFang SC',
      'Noto Sans CJK SC',
      'Segoe UI',
      'Roboto',
      'sans-serif',
    ],
    appBarTheme: AppBarTheme(
      backgroundColor: Colors.transparent,
      foregroundColor: palette.ink,
      elevation: 0,
      scrolledUnderElevation: 0,
      surfaceTintColor: Colors.transparent,
    ),
    cardTheme: CardThemeData(
      color: palette.glassFill,
      elevation: 0,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(color: palette.border, width: 1),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: isDark ? const Color(0xF0131926) : const Color(0xF2FFFFFF),
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: BorderSide(
          color: isDark
              ? Colors.white.withValues(alpha: 0.16)
              : Colors.white.withValues(alpha: 0.90),
        ),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: isDark
          ? Colors.white.withValues(alpha: 0.05)
          : Colors.white.withValues(alpha: 0.68),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: palette.border),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: palette.border),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: palette.ink, width: 1.3),
      ),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: palette.ink,
        foregroundColor: isDark ? const Color(0xFF080B12) : Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 11),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: palette.ink,
        backgroundColor: isDark
            ? Colors.white.withValues(alpha: 0.05)
            : Colors.white.withValues(alpha: 0.52),
        side: BorderSide(
          color: isDark
              ? Colors.white.withValues(alpha: 0.16)
              : palette.borderStrong.withValues(alpha: 0.8),
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: isDark ? const Color(0xE81E293B) : const Color(0xE80F172A),
      contentTextStyle: const TextStyle(color: Colors.white, fontSize: 13),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
  );
}
