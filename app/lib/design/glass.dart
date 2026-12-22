/// Liquid Glass & M3E Expressive surface primitives for the Refraction design
/// direction. All colours derive from [AtColors.current] so light and dark
/// palettes stay in sync.
library;

import 'dart:ui' show ImageFilter;

import 'package:flutter/widgets.dart';

import 'tokens.dart';

/// Shared corner radii for Refraction surfaces and controls.
abstract final class AtGlassRadii {
  static const pill = 999.0;
  static const sheet = 28.0;
  static const chrome = 24.0;
  static const region = 22.0;
  static const menu = 24.0;
  static const card = 18.0;
  static const control = 14.0;
  static const chip = 999.0;
}

/// Adaptive light/dark glass fills, specular rims, tonal wells, and ambient
/// shadows derived purely from [AtColors.current].
abstract final class AtGlassTokens {
  static bool get isDark => identical(AtColors.current, AtPalette.dark);

  /// Translucent glass fill; higher-opacity frosted surface when [highContrast]
  /// is enabled.
  static Color glassFill({bool strong = false, bool highContrast = false}) {
    if (highContrast) return AtColors.paper;
    if (isDark) {
      final obsidian = Color.lerp(AtColors.tile, AtColors.paper, 0.25) ?? AtColors.paper;
      return obsidian.withValues(alpha: strong ? 0.80 : 0.66);
    }
    return AtColors.paper.withValues(alpha: strong ? 0.82 : 0.68);
  }

  /// Tonal surface fill for detached M3E overlays, sheets, and menus.
  static Color tonalSurface() => AtColors.paper.withValues(alpha: isDark ? 0.94 : 0.96);

  /// Soft tonal well fill for nested tiles, ghost buttons, and chips.
  static Color tonalWell() => AtColors.tile.withValues(alpha: isDark ? 0.56 : 0.68);

  /// Specular rim highlight color.
  static Color specularRim({bool side = false}) {
    if (isDark) {
      return Color.fromRGBO(255, 255, 255, side ? 0.08 : 0.12);
    }
    return Color.fromRGBO(255, 255, 255, side ? 0.36 : 0.65);
  }

  /// Subtle adaptive border hairline derived from [AtColors.current].
  static Color border() => AtColors.ink.withValues(alpha: isDark ? 0.12 : 0.09);

  /// Soft ambient elevation shadow.
  static List<BoxShadow> ambientShadow({bool elevated = true}) {
    if (isDark) {
      return [
        BoxShadow(
          color: const Color(0x70000000),
          blurRadius: elevated ? 40 : 24,
          offset: Offset(0, elevated ? 16 : 8),
        ),
        const BoxShadow(
          color: Color(0x47000000),
          blurRadius: 10,
          offset: Offset(0, 2),
        ),
      ];
    }
    return [
      BoxShadow(
        color: AtColors.ink.withValues(alpha: elevated ? 0.10 : 0.07),
        blurRadius: elevated ? 36 : 20,
        offset: Offset(0, elevated ? 14 : 6),
      ),
      BoxShadow(
        color: AtColors.ink.withValues(alpha: 0.05),
        blurRadius: 8,
        offset: const Offset(0, 2),
      ),
    ];
  }
}

/// Floating Liquid Glass container using [RepaintBoundary], [ClipRRect], and
/// [BackdropFilter]. Automatically disables blur and switches to a
/// higher-opacity frosted surface when [MediaQuery.highContrastOf] is true.
class AtGlass extends StatelessWidget {
  const AtGlass({
    required this.child,
    this.borderRadius = AtGlassRadii.chrome,
    this.padding,
    this.blurSigma = 24.0,
    this.strong = false,
    this.border = true,
    this.shadow = true,
    this.color,
    this.borderColor,
    super.key,
  });

  final Widget child;
  final double borderRadius;
  final EdgeInsetsGeometry? padding;
  final double blurSigma;
  final bool strong;
  final bool border;
  final bool shadow;
  final Color? color;
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    final highContrast = MediaQuery.highContrastOf(context);
    final radius = BorderRadius.circular(borderRadius);
    final fill = color ?? AtGlassTokens.glassFill(strong: strong, highContrast: highContrast);
    final rimColor = borderColor ?? (highContrast ? AtColors.line : AtGlassTokens.border());

    final content = padding == null ? child : Padding(padding: padding!, child: child);
    final surface = DecoratedBox(
      decoration: BoxDecoration(
        color: fill,
        borderRadius: radius,
        border: border ? Border.all(color: rimColor) : null,
      ),
      child: content,
    );

    final filtered = highContrast || blurSigma <= 0
        ? surface
        : BackdropFilter(
            filter: ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
            child: surface,
          );

    final clipped = ClipRRect(
      borderRadius: radius,
      child: filtered,
    );

    return RepaintBoundary(
      child: shadow
          ? DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: radius,
                boxShadow: AtGlassTokens.ambientShadow(elevated: true),
              ),
              child: clipped,
            )
          : clipped,
    );
  }
}

/// Detached M3E Expressive tonal overlay, sheet, or menu container with
/// rounded corners, tonal surface fill, subtle hairline, elevation shadow,
/// and an optional grab handle pill for mobile bottom sheets.
class AtM3eSurface extends StatelessWidget {
  const AtM3eSurface({
    required this.child,
    this.borderRadius = AtGlassRadii.sheet,
    this.padding,
    this.color,
    this.border = true,
    this.shadow = true,
    this.grabHandle = false,
    super.key,
  });

  final Widget child;
  final double borderRadius;
  final EdgeInsetsGeometry? padding;
  final Color? color;
  final bool border;
  final bool shadow;
  final bool grabHandle;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(borderRadius);
    final fill = color ?? AtGlassTokens.tonalSurface();
    final content = padding == null ? child : Padding(padding: padding!, child: child);

    final body = grabHandle
        ? Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 10),
              DecoratedBox(
                decoration: BoxDecoration(
                  color: AtColors.line,
                  borderRadius: BorderRadius.circular(AtGlassRadii.pill),
                ),
                child: const SizedBox(width: 36, height: 4),
              ),
              content,
            ],
          )
        : content;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: fill,
        borderRadius: radius,
        border: border ? Border.all(color: AtGlassTokens.border()) : null,
        boxShadow: shadow ? AtGlassTokens.ambientShadow(elevated: true) : null,
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: body,
      ),
    );
  }
}
