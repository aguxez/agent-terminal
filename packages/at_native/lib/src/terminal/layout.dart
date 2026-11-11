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

  double get contentWidth => cellWidth;
}

/// Picks the largest font size at which [cols] x [rows] cells fit in
/// [availableWidth] x [availableHeight]; never larger than [maxFontSize].
///
/// [advancePerEm] and [lineHeightPerEm] are the font's advance and line height
/// divided by its size, measured once by the painter.
TerminalLayout layoutTerminal({
  required double availableWidth,
  required double availableHeight,
  required int cols,
  required int rows,
  required double advancePerEm,
  required double lineHeightPerEm,
  double maxFontSize = 14,
  double minFontSize = 2,
}) {
  assert(cols > 0 && rows > 0);
  assert(advancePerEm > 0 && lineHeightPerEm > 0);
  final byWidth = availableWidth / (cols * advancePerEm);
  final byHeight = availableHeight / (rows * lineHeightPerEm);
  final fontSize = (byWidth < byHeight ? byWidth : byHeight).clamp(
    minFontSize,
    maxFontSize,
  );
  return TerminalLayout(
    fontSize: fontSize,
    cellWidth: fontSize * advancePerEm,
    cellHeight: fontSize * lineHeightPerEm,
  );
}
