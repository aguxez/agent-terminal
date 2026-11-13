/// Text selection on the raw grid: which cells are picked, and the text they
/// hold, kept apart from the view so it can be tested without a painter.
library;

import 'dart:math' as math;

import 'snapshot.dart';

/// A cell of the grid, its row counted from the top of the scrollback.
final class GridPoint implements Comparable<GridPoint> {
  const GridPoint(this.row, this.col);

  final int row;
  final int col;

  @override
  int compareTo(GridPoint other) =>
      row != other.row ? row.compareTo(other.row) : col.compareTo(other.col);

  @override
  bool operator ==(Object other) =>
      other is GridPoint && other.row == row && other.col == col;

  @override
  int get hashCode => Object.hash(row, col);

  @override
  String toString() => 'GridPoint($row, $col)';
}

/// Cells from [start] to [end], both included, in reading order.
final class GridSelection {
  GridSelection(GridPoint a, GridPoint b)
      : start = a.compareTo(b) <= 0 ? a : b,
        end = a.compareTo(b) <= 0 ? b : a;

  final GridPoint start;
  final GridPoint end;

  /// Columns of [row] inside the selection as `[from, to]`, or null when the
  /// row is outside it. [cols] is the grid's width.
  (int, int)? colsOn(int row, int cols) {
    if (row < start.row || row > end.row) return null;
    final from = row == start.row ? start.col : 0;
    final to = row == end.row ? end.col : cols - 1;
    return (from, math.min(to, cols - 1));
  }

  @override
  bool operator ==(Object other) =>
      other is GridSelection && other.start == start && other.end == end;

  @override
  int get hashCode => Object.hash(start, end);
}

/// The text of each column of a row: a grapheme where one starts, '' on the
/// second column of a wide character, null where the row has no cell.
List<String?> rowCells(List<CellRun> runs, int cols) {
  final cells = List<String?>.filled(math.max(cols, 0), null);
  for (final run in runs) {
    var col = run.startCol;
    String? cluster;
    var clusterCol = col;
    var joinNext = false;
    void place() {
      final text = cluster;
      if (text == null) return;
      final width = cellWidth(text.runes.first);
      if (clusterCol < cells.length) cells[clusterCol] = text;
      if (width == 2 && clusterCol + 1 < cells.length) cells[clusterCol + 1] = '';
      col = clusterCol + width;
      cluster = null;
    }

    for (final rune in run.text.runes) {
      final char = String.fromCharCode(rune);
      // Marks and joiners belong to the grapheme before them, as ghostty
      // stored them in one cell.
      if (cluster != null && (joinNext || _joins(rune))) {
        cluster = cluster! + char;
        joinNext = rune == 0x200D;
        continue;
      }
      place();
      cluster = char;
      clusterCol = col;
      joinNext = false;
    }
    place();
  }
  return cells;
}

bool _joins(int rune) =>
    (rune >= 0x0300 && rune <= 0x036F) ||
    (rune >= 0x1AB0 && rune <= 0x1AFF) ||
    (rune >= 0x20D0 && rune <= 0x20FF) ||
    (rune >= 0xFE00 && rune <= 0xFE0F) ||
    (rune >= 0x1F3FB && rune <= 0x1F3FF) ||
    rune == 0x200D;

bool _blank(String? cell) => cell == null || cell.trim().isEmpty;

/// The word under [col]: the run of non-blank cells around it, or the cell
/// alone when it is blank.
GridSelection wordAt(List<String?> cells, int row, int col) {
  if (cells.isEmpty) return GridSelection(GridPoint(row, 0), GridPoint(row, 0));
  final at = col.clamp(0, cells.length - 1);
  if (_blank(cells[at])) return GridSelection(GridPoint(row, at), GridPoint(row, at));
  var from = at;
  // A wide character's second column ('') is part of the word it ends.
  while (from > 0 && (!_blank(cells[from - 1]) || cells[from - 1] == '')) {
    from--;
  }
  var to = at;
  while (to < cells.length - 1 &&
      (!_blank(cells[to + 1]) || cells[to + 1] == '')) {
    to++;
  }
  return GridSelection(GridPoint(row, from), GridPoint(row, to));
}

/// The selected text, one line per row with its trailing blanks dropped.
/// [rowAt] gives a row's cells by its absolute number.
String selectedText(
  GridSelection selection,
  int cols,
  List<String?> Function(int row) rowAt,
) {
  final lines = <String>[];
  for (var row = selection.start.row; row <= selection.end.row; row++) {
    final span = selection.colsOn(row, cols);
    if (span == null) continue;
    final cells = rowAt(row);
    final line = StringBuffer();
    for (var col = span.$1; col <= span.$2 && col < cells.length; col++) {
      line.write(cells[col] ?? ' ');
    }
    lines.add(line.toString().trimRight());
  }
  return lines.join('\n');
}
