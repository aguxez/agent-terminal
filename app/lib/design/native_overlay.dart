/// Platform chrome primitives for the iOS 26 Liquid Glass and Android 16
/// Material 3 Expressive overlay layer (`AtColors` for content, native chrome
/// only for floating overlays).
library;

import 'dart:ui' show ImageFilter, MaskFilter;

import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/widgets.dart';

import 'tokens.dart';

/// Which platform's overlay chrome language applies.
enum PlatformOverlayStyle { ios, android }

/// iOS and macOS draw Liquid Glass; Android, Linux, and other platforms draw
/// Material 3 Expressive solid tonal surfaces.
PlatformOverlayStyle platformOverlayStyleFor(TargetPlatform platform) {
  return platform == TargetPlatform.iOS || platform == TargetPlatform.macOS
      ? PlatformOverlayStyle.ios
      : PlatformOverlayStyle.android;
}

/// The overlay style of the running platform.
PlatformOverlayStyle platformOverlayStyleOf(BuildContext context) =>
    platformOverlayStyleFor(defaultTargetPlatform);

/// Liquid Glass tokens for iOS 26 / macOS (neutral tints only, no new hues).
final class LiquidGlassTokens {
  const LiquidGlassTokens({
    required this.tint,
    required this.tintStrong,
    required this.rim,
    required this.rimLow,
    required this.innerGlow,
    required this.highlight,
    required this.scrim,
    required this.blurSigma,
    required this.shadows,
  });

  final Color tint;
  final Color tintStrong;
  final Color rim;
  final Color rimLow;
  final Color innerGlow;
  final Color highlight;
  final Color scrim;
  final double blurSigma;
  final List<BoxShadow> shadows;

  static const light = LiquidGlassTokens(
    tint: Color(0x8FFFFFFF),
    tintStrong: Color(0xC2FFFFFF),
    rim: Color(0xF2FFFFFF),
    rimLow: Color(0x33FFFFFF),
    innerGlow: Color(0x80FFFFFF),
    highlight: Color(0x12000000),
    scrim: Color(0x24000000),
    blurSigma: 10.0,
    shadows: [
      BoxShadow(color: Color(0x1F000000), offset: Offset(0, 10), blurRadius: 30),
      BoxShadow(color: Color(0x12000000), offset: Offset(0, 1), blurRadius: 4),
    ],
  );

  static const dark = LiquidGlassTokens(
    tint: Color(0x801E1E1E),
    tintStrong: Color(0xBD1E1E1E),
    rim: Color(0x61FFFFFF),
    rimLow: Color(0x0DFFFFFF),
    innerGlow: Color(0x1FFFFFFF),
    highlight: Color(0x1FFFFFFF),
    scrim: Color(0x66000000),
    blurSigma: 10.0,
    shadows: [
      BoxShadow(color: Color(0x80000000), offset: Offset(0, 10), blurRadius: 30),
      BoxShadow(color: Color(0x4D000000), offset: Offset(0, 1), blurRadius: 4),
    ],
  );

  static LiquidGlassTokens ofCurrent() =>
      identical(AtColors.current, AtPalette.dark) ? dark : light;
}

/// Material 3 Expressive tokens for Android 16 (solid tonal surfaces, zero blur).
final class M3ExpressiveTokens {
  const M3ExpressiveTokens({
    required this.scrim,
    required this.floatingToolbarShadows,
    required this.menuShadows,
  });

  static const double cornerSmall = 8;
  static const double cornerMedium = 12;
  static const double cornerLarge = 16;
  static const double cornerLargeIncreased = 20;
  static const double cornerFull = 999;

  final Color scrim;
  final List<BoxShadow> floatingToolbarShadows;
  final List<BoxShadow> menuShadows;

  static const light = M3ExpressiveTokens(
    scrim: Color(0x52000000),
    floatingToolbarShadows: [
      BoxShadow(color: Color(0x24000000), offset: Offset(0, 6), blurRadius: 16),
      BoxShadow(color: Color(0x1A000000), offset: Offset(0, 1), blurRadius: 3),
    ],
    menuShadows: [
      BoxShadow(color: Color(0x1F000000), offset: Offset(0, 3), blurRadius: 10),
      BoxShadow(color: Color(0x14000000), offset: Offset(0, 1), blurRadius: 2),
    ],
  );

  static const dark = M3ExpressiveTokens(
    scrim: Color(0x8F000000),
    floatingToolbarShadows: [
      BoxShadow(color: Color(0x24000000), offset: Offset(0, 6), blurRadius: 16),
      BoxShadow(color: Color(0x1A000000), offset: Offset(0, 1), blurRadius: 3),
    ],
    menuShadows: [
      BoxShadow(color: Color(0x1F000000), offset: Offset(0, 3), blurRadius: 10),
      BoxShadow(color: Color(0x14000000), offset: Offset(0, 1), blurRadius: 2),
    ],
  );

  static M3ExpressiveTokens ofCurrent() =>
      identical(AtColors.current, AtPalette.dark) ? dark : light;
}

/// A floating Liquid Glass surface: outer shadow, backdrop blur, neutral tint,
/// 135-degree specular rim and inner edge lensing glow.
class LiquidGlassSurface extends StatelessWidget {
  const LiquidGlassSurface({
    super.key,
    required this.child,
    this.borderRadius = BorderRadius.zero,
    this.strong = false,
    this.blurSigma,
    this.padding,
    this.width,
    this.height,
    this.backgroundColorOverride,
    this.reduceTransparency,
  });

  final Widget child;
  final BorderRadius borderRadius;
  final bool strong;
  final double? blurSigma;
  final EdgeInsetsGeometry? padding;
  final double? width;
  final double? height;
  final Color? backgroundColorOverride;
  final bool? reduceTransparency;

  @override
  Widget build(BuildContext context) {
    final tokens = LiquidGlassTokens.ofCurrent();
    final reduce = reduceTransparency ?? MediaQuery.highContrastOf(context);
    final sigma = blurSigma ?? tokens.blurSigma;
    final content = padding == null
        ? child
        : Padding(padding: padding!, child: child);

    final Widget glass;
    if (reduce) {
      glass = DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: borderRadius,
          border: Border.all(color: AtColors.line),
        ),
        child: ColoredBox(color: AtColors.paper, child: content),
      );
    } else {
      final tint =
          backgroundColorOverride ?? (strong ? tokens.tintStrong : tokens.tint);
      glass = BackdropFilter(
        filter: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
        child: ColoredBox(
          color: tint,
          child: CustomPaint(
            foregroundPainter: _LiquidGlassRimPainter(
              borderRadius: borderRadius,
              rim: tokens.rim,
              rimLow: tokens.rimLow,
              innerGlow: tokens.innerGlow,
            ),
            child: content,
          ),
        ),
      );
    }

    return RepaintBoundary(
      child: Container(
        width: width,
        height: height,
        decoration: BoxDecoration(
          borderRadius: borderRadius,
          boxShadow: tokens.shadows,
        ),
        child: ClipRRect(borderRadius: borderRadius, child: glass),
      ),
    );
  }
}

class _LiquidGlassRimPainter extends CustomPainter {
  const _LiquidGlassRimPainter({
    required this.borderRadius,
    required this.rim,
    required this.rimLow,
    required this.innerGlow,
  });

  final BorderRadius borderRadius;
  final Color rim;
  final Color rimLow;
  final Color innerGlow;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rrect = borderRadius.toRRect(rect);

    canvas.save();
    canvas.clipRRect(rrect);
    final glow = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5
      ..color = innerGlow
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4);
    canvas.drawRRect(rrect.deflate(1), glow);
    canvas.restore();

    final shader = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: <Color>[rim, rimLow, rim.withValues(alpha: 0), rimLow, rim],
      stops: const <double>[0.0, 0.3, 0.55, 0.78, 1.0],
    ).createShader(rect);
    final rimPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..shader = shader;
    canvas.drawRRect(rrect.deflate(0.5), rimPaint);
  }

  @override
  bool shouldRepaint(covariant _LiquidGlassRimPainter oldDelegate) {
    return oldDelegate.borderRadius != borderRadius ||
        oldDelegate.rim != rim ||
        oldDelegate.rimLow != rimLow ||
        oldDelegate.innerGlow != innerGlow;
  }
}

/// Android 16 Material 3 Expressive surface: solid tonal surface, zero blur,
/// elevation shadows, and M3E corner radii. Never draws a solid black border.
class M3ExpressiveSurface extends StatelessWidget {
  const M3ExpressiveSurface({
    super.key,
    required this.child,
    this.borderRadius = const BorderRadius.all(
      Radius.circular(M3ExpressiveTokens.cornerLarge),
    ),
    this.surfaceColor,
    this.shadows,
    this.padding,
    this.width,
    this.height,
  });

  final Widget child;
  final BorderRadius borderRadius;
  final Color? surfaceColor;
  final List<BoxShadow>? shadows;
  final EdgeInsetsGeometry? padding;
  final double? width;
  final double? height;

  @override
  Widget build(BuildContext context) {
    final tokens = M3ExpressiveTokens.ofCurrent();
    final content = padding == null
        ? child
        : Padding(padding: padding!, child: child);

    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: surfaceColor ?? AtColors.paper,
        borderRadius: borderRadius,
        boxShadow: shadows ?? tokens.floatingToolbarShadows,
      ),
      child: ClipRRect(borderRadius: borderRadius, child: content),
    );
  }
}

/// Selects Liquid Glass (iOS/macOS) or Material 3 Expressive (Android/Linux)
/// for a floating overlay surface.
class NativeOverlaySurface extends StatelessWidget {
  const NativeOverlaySurface({
    super.key,
    required this.child,
    this.borderRadius = const BorderRadius.all(
      Radius.circular(M3ExpressiveTokens.cornerFull),
    ),
    this.strong = false,
    this.padding,
    this.width,
    this.height,
    this.styleOverride,
    this.m3SurfaceColor,
    this.m3Shadows,
    this.reduceTransparency,
  });

  final Widget child;
  final BorderRadius borderRadius;
  final bool strong;
  final EdgeInsetsGeometry? padding;
  final double? width;
  final double? height;
  final PlatformOverlayStyle? styleOverride;
  final Color? m3SurfaceColor;
  final List<BoxShadow>? m3Shadows;
  final bool? reduceTransparency;

  @override
  Widget build(BuildContext context) {
    final style = styleOverride ?? platformOverlayStyleOf(context);
    if (style == PlatformOverlayStyle.ios) {
      return LiquidGlassSurface(
        borderRadius: borderRadius,
        strong: strong,
        padding: padding,
        width: width,
        height: height,
        reduceTransparency: reduceTransparency,
        child: child,
      );
    }
    return M3ExpressiveSurface(
      borderRadius: borderRadius,
      surfaceColor: m3SurfaceColor,
      shadows: m3Shadows,
      padding: padding,
      width: width,
      height: height,
      child: child,
    );
  }
}

/// Platform-aware tokens for items rendered inside a floating overlay or menu.
abstract final class NativeOverlayChrome {
  static double itemRadius(PlatformOverlayStyle style) =>
      style == PlatformOverlayStyle.ios ? 8.0 : M3ExpressiveTokens.cornerMedium;

  static Color hoverFill(PlatformOverlayStyle style) =>
      style == PlatformOverlayStyle.ios
          ? LiquidGlassTokens.ofCurrent().highlight
          : AtColors.tile;

  static Color separatorColor(PlatformOverlayStyle style) =>
      style == PlatformOverlayStyle.ios
          ? AtColors.line.withValues(alpha: 0.6)
          : AtColors.line;
}

/// Modal bottom sheet overlay: edge-to-edge with top-only 28dp corners on both
/// iOS 26 Liquid Glass and Android 16 Material 3 Expressive so horizontal
/// margins on compact phones stay intact.
class NativeSheetSurface extends StatelessWidget {
  const NativeSheetSurface({
    super.key,
    required this.child,
    this.grabHandle = true,
    this.padding,
    this.styleOverride,
    this.reduceTransparency,
  });

  static const BorderRadius sheetRadius = BorderRadius.vertical(
    top: Radius.circular(28),
  );

  final Widget child;
  final bool grabHandle;
  final EdgeInsetsGeometry? padding;
  final PlatformOverlayStyle? styleOverride;
  final bool? reduceTransparency;

  @override
  Widget build(BuildContext context) {
    final style = styleOverride ?? platformOverlayStyleOf(context);
    final inner = padding == null
        ? child
        : Padding(padding: padding!, child: child);
    final body = grabHandle
        ? Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const SizedBox(height: 10),
              DecoratedBox(
                decoration: BoxDecoration(
                  color: AtColors.line,
                  borderRadius: BorderRadius.circular(
                    M3ExpressiveTokens.cornerFull,
                  ),
                ),
                child: const SizedBox(width: 32, height: 4),
              ),
              const SizedBox(height: 4),
              inner,
            ],
          )
        : inner;

    if (style == PlatformOverlayStyle.ios) {
      return LiquidGlassSurface(
        borderRadius: sheetRadius,
        strong: true,
        reduceTransparency: reduceTransparency,
        child: body,
      );
    }
    final tokens = M3ExpressiveTokens.ofCurrent();
    return M3ExpressiveSurface(
      borderRadius: sheetRadius,
      shadows: tokens.floatingToolbarShadows,
      child: body,
    );
  }
}

/// Floating menu, popover, command palette, or tooltip overlay: Liquid Glass
/// on iOS/macOS and Material 3 Expressive solid tonal surface on Android/Linux.
class NativeMenuSurface extends StatelessWidget {
  const NativeMenuSurface({
    super.key,
    required this.child,
    this.radius,
    this.padding,
    this.styleOverride,
    this.reduceTransparency,
  });

  final Widget child;
  final double? radius;
  final EdgeInsetsGeometry? padding;
  final PlatformOverlayStyle? styleOverride;
  final bool? reduceTransparency;

  @override
  Widget build(BuildContext context) {
    final style = styleOverride ?? platformOverlayStyleOf(context);
    final r = radius ?? M3ExpressiveTokens.cornerLarge;
    final br = BorderRadius.circular(r);
    if (style == PlatformOverlayStyle.ios) {
      return LiquidGlassSurface(
        borderRadius: br,
        strong: true,
        padding: padding,
        reduceTransparency: reduceTransparency,
        child: child,
      );
    }
    final tokens = M3ExpressiveTokens.ofCurrent();
    return M3ExpressiveSurface(
      borderRadius: br,
      shadows: tokens.menuShadows,
      padding: padding,
      child: child,
    );
  }
}

/// Soft multi-stop gradient wash easing chat content under the floating
/// Accessory pill. Never draws a hard blur cutoff.
class NativeScrollEdge extends StatelessWidget {
  const NativeScrollEdge({super.key, this.height = 76.0});

  final double height;

  @override
  Widget build(BuildContext context) {
    final bg = AtColors.bg;
    return IgnorePointer(
      child: SizedBox(
        height: height,
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: <Color>[
                bg.withValues(alpha: 0.0),
                bg.withValues(alpha: 0.08),
                bg.withValues(alpha: 0.34),
                bg.withValues(alpha: 0.72),
              ],
              stops: const <double>[0.0, 0.35, 0.7, 1.0],
            ),
          ),
        ),
      ),
    );
  }
}
