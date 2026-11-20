import 'dart:math' as math;

import 'selection.dart';
import 'snapshot.dart';

/// A local display projection. Source coordinates stay intact for input and copy.
final class WrappedGrid {
  WrappedGrid(this.source, int columns) : cols = math.max(2, columns) {
    for (var i = 0; i < source.rowsData.length; i++) {
      final runs = source.rowsData[i];
      final ascii = runs.every((run) =>
          run.text.length == run.endCol - run.startCol &&
          run.text.codeUnits.every((unit) => unit < 128));
      final cells = ascii ? null : rowCells(runs, source.cols);
      var end = 0;
      if (cells == null) {
        for (final run in runs) {
          final trimmed = run.text.trimRight();
          if (trimmed.isNotEmpty) end = math.max(end, run.startCol + trimmed.length);
        }
      } else {
        for (var col = 0; col < cells.length; col++) {
          final text = cells[col];
          if (text != null && (text.isEmpty || text.trim().isNotEmpty)) end = col + 1;
        }
      }
      for (final run in runs) {
        if (run.style.bg != source.background) end = math.max(end, run.endCol);
      }
      final row = source.topRow + i;
      if (source.cursorVisible && row == source.cursorRow) {
        end = math.max(end, (source.cursorCol ?? 0) + 1);
      }
      var start = 0;
      do {
        var stop = math.min(start + cols, end);
        // A wide glyph stays together when it lands across the right edge.
        if (stop < end && cells != null && cells[stop] == '') stop--;
        final projected = <Cell>[];
        final segments = <CellRun>[];
        for (final run in runs) {
          if (cells == null) {
            final from = math.max(start, run.startCol);
            final to = math.min(stop, run.endCol);
            if (from < to) {
              segments.add(CellRun(startCol: from - start, endCol: to - start,
                  text: run.text.substring(from - run.startCol, to - run.startCol),
                  style: run.style));
            }
            continue;
          }
          for (var col = math.max(start, run.startCol);
              col < math.min(stop, run.endCol); col++) {
            final text = cells[col];
            if (text == null || text.isEmpty) continue;
            projected.add(Cell(
              col: col - start,
              text: text,
              width: cellWidth(text.runes.first),
              style: run.style,
            ));
          }
        }
        starts.add(GridPoint(row, start));
        rows.add(cells == null ? segments : buildRuns(projected));
        start = stop;
      } while (start < end);
    }
  }

  final TerminalSnapshot source;
  final int cols;
  final starts = <GridPoint>[];
  final rows = <List<CellRun>>[];

  GridPoint sourcePoint(GridPoint display) {
    if (starts.isEmpty) return const GridPoint(0, 0);
    final start = starts[display.row.clamp(0, starts.length - 1)];
    return GridPoint(start.row, (start.col + display.col).clamp(0, source.cols - 1));
  }

  GridPoint displayPoint(GridPoint sourcePoint) {
    var low = 0;
    var high = starts.length;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      if (starts[middle].compareTo(sourcePoint) <= 0) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    final row = math.max(0, low - 1);
    return GridPoint(row, (sourcePoint.col - starts[row].col).clamp(0, cols - 1));
  }

  String copy(GridSelection selection) => selectedText(
        GridSelection(sourcePoint(selection.start), sourcePoint(selection.end)),
        source.cols,
        (row) => rowCells(source.rowsData[row - source.topRow], source.cols),
      );

  TerminalSnapshot window(int first, int count) {
    final top = first.clamp(0, math.max(0, rows.length - 1)).toInt();
    final cursor = source.cursorRow == null || source.cursorCol == null || starts.isEmpty
        ? null
        : displayPoint(GridPoint(source.cursorRow!, source.cursorCol!));
    return TerminalSnapshot(
      cols: cols,
      topRow: top,
      version: source.version,
      rowsData: rows.sublist(top, math.min(rows.length, top + count)),
      cursorCol: cursor?.col,
      cursorRow: cursor?.row,
      cursorVisible: source.cursorVisible,
      background: source.background,
      foreground: source.foreground,
    );
  }
}
