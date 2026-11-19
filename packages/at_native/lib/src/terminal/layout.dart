/// Font/cell geometry for the raw view. Pure math so it can be tested without
/// a render surface: the painter measures the font once and passes the
/// per-em values in.
library;

import 'dart:math' as math;

final class TerminalLayout {
  const TerminalLayout({
    required this.fontSize,
    required this.cellWidth,
    required this.cellHeight,
  });

  final double fontSize;
  final double cellWidth;
  final double cellHeight;
}

/// Picks the font size at which [cols] cells span [availableWidth], within
/// [minFontSize]..[maxFontSize]. Height is not fitted: a grid taller than the
/// view scrolls, so the text stays as large as the width allows.
///
/// [advancePerEm] and [lineHeightPerEm] are the font's advance and line height
/// divided by its size, measured once by the painter.
TerminalLayout layoutTerminal({
  required double availableWidth,
  required int cols,
  required double advancePerEm,
  required double lineHeightPerEm,
  double maxFontSize = 14,
  double minFontSize = 2,
}) {
  assert(cols > 0);
  assert(advancePerEm > 0 && lineHeightPerEm > 0);
  final fontSize = (availableWidth / (cols * advancePerEm)).clamp(
    minFontSize,
    maxFontSize,
  );
  return layoutAtSize(
    fontSize: fontSize,
    advancePerEm: advancePerEm,
    lineHeightPerEm: lineHeightPerEm,
  );
}

TerminalLayout layoutAtSize({
  required double fontSize,
  required double advancePerEm,
  required double lineHeightPerEm,
}) =>
    TerminalLayout(
      fontSize: fontSize,
      cellWidth: fontSize * advancePerEm,
      cellHeight: fontSize * lineHeightPerEm,
    );

/// Text below this is hard to read on a phone, so the raw view opens here
/// when fitting the width would go smaller (Open Design decision BB).
const double readableFontSize = 11;

/// The largest a pinch zooms the raw view to.
const double maxZoomFontSize = 16;

/// The size the raw view opens at: readable, or the fit when that is larger.
double openingFontSize(double fit) => math.max(fit, readableFontSize);

/// [fontSize] kept between fitting the width and [maxZoomFontSize] (or the
/// fit, when it is larger).
double clampZoom(double fontSize, double fit) =>
    fontSize.clamp(fit, math.max(maxZoomFontSize, fit));

/// Where a double tap goes from [current]: fitted when zoomed in, readable
/// when fitted. Null when the fit is already readable, so there is nothing
/// to toggle.
double? toggledFontSize(double current, double fit) {
  if (fit >= readableFontSize) return null;
  return current > fit + 0.5 ? fit : readableFontSize;
}
