/// Which viewport positions to read so a window of rows can be drawn.
library;

/// The rows asked of libghostty-vt for one paint, and where to put its viewport
/// to read them.
final class RowWindow {
  const RowWindow({
    required this.topRow,
    required this.count,
    required this.captures,
  });

  /// Absolute row of the window's first row: 0 is the top of the scrollback.
  final int topRow;

  /// Rows the window was asked for; a capture supplies at most [screenRows] of
  /// them.
  final int count;

  /// Viewport positions to capture, ascending, each covering [screenRows] rows.
  final List<int> captures;

  bool get isEmpty => count <= 0 || captures.isEmpty;
}

/// Plans the captures for rows [firstRow, firstRow + rowCount).
///
/// libghostty-vt's render state hands back one viewport ([screenRows] rows), so
/// a window taller than the screen is read as successive viewport positions.
/// [maxFirstRow] is the last row the viewport can start at, which is the
/// scrollback depth: a request past it is pulled back so the live screen is
/// still drawn, and it never asks for rows the terminal cannot show.
RowWindow planRowWindow({
  required int firstRow,
  required int rowCount,
  required int screenRows,
  required int maxFirstRow,
}) {
  if (rowCount <= 0 || screenRows <= 0) {
    return const RowWindow(topRow: 0, count: 0, captures: <int>[]);
  }
  final last = maxFirstRow < 0 ? 0 : maxFirstRow;
  // The terminal ends at the live screen's bottom row, so a window is pulled
  // back only as far as it must to end there: pulling it to the viewport's
  // last position would drop the rows the view still shows below it.
  final end = last + screenRows;
  final latest = end - rowCount < 0 ? 0 : end - rowCount;
  final top = firstRow < 0
      ? 0
      : firstRow > latest
          ? latest
          : firstRow;
  // Each capture reads a screen; one that would start past the scrollback
  // depth is pulled back to it and is the last.
  final captures = <int>[];
  for (var pos = top; pos < top + rowCount; pos += screenRows) {
    final at = pos > last ? last : pos;
    if (captures.isEmpty || captures.last != at) captures.add(at);
    if (at == last) break;
  }
  return RowWindow(
    topRow: top,
    count: rowCount,
    captures: captures.isEmpty ? <int>[top] : captures,
  );
}
