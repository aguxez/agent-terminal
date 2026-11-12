/// Font/cell geometry for the raw view. Pure math so it can be tested without
/// a render surface: the painter measures the font once and passes the
/// per-em values in.
library;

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
  return TerminalLayout(
    fontSize: fontSize,
    cellWidth: fontSize * advancePerEm,
    cellHeight: fontSize * lineHeightPerEm,
  );
}
