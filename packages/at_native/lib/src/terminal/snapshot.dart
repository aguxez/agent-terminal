/// A frame of the visible grid, decoupled from libghostty-vt so the layout and
/// run-merging logic can be unit tested without native code.
library;

import 'dart:ui' show Color;

import 'package:flutter/foundation.dart' show Listenable;

/// A terminal that can hand out a window of its grid; implemented by the
/// native terminal behind [AtNative.terminalView].
abstract interface class SnapshotSource implements Listenable {
  /// Rows [firstRow, firstRow + rows) counted from the top of the scrollback,
  /// the last one being the live screen's. The terminal's own viewport is left
  /// on the live screen afterwards, so new output keeps landing there.
  TerminalSnapshot captureWindow({required int firstRow, required int rows});
}

/// Display width of [codepoint] in cells: 2 for East Asian wide and fullwidth
/// characters, emoji and other planes, else 1. Combining marks are handled by
/// the grapheme cluster they belong to and never arrive here alone.
int cellWidth(int codepoint) {
  if (codepoint < 0x1100) return 1;
  if (codepoint >= 0x1100 && codepoint <= 0x115F) return 2;
  if (codepoint >= 0x2E80 && codepoint <= 0x303E) return 2;
  if (codepoint >= 0x3041 && codepoint <= 0x33FF) return 2;
  if (codepoint >= 0x3400 && codepoint <= 0x4DBF) return 2;
  if (codepoint >= 0x4E00 && codepoint <= 0x9FFF) return 2;
  if (codepoint >= 0xA000 && codepoint <= 0xA4CF) return 2;
  if (codepoint >= 0xA960 && codepoint <= 0xA97F) return 2;
  if (codepoint >= 0xAC00 && codepoint <= 0xD7A3) return 2;
  if (codepoint >= 0xF900 && codepoint <= 0xFAFF) return 2;
  if (codepoint >= 0xFE10 && codepoint <= 0xFE19) return 2;
  if (codepoint >= 0xFE30 && codepoint <= 0xFE6F) return 2;
  if (codepoint >= 0xFF00 && codepoint <= 0xFF60) return 2;
  if (codepoint >= 0xFFE0 && codepoint <= 0xFFE6) return 2;
  if (codepoint >= 0x1F300 && codepoint <= 0x1FAFF) return 2;
  if (codepoint >= 0x20000 && codepoint <= 0x3FFFD) return 2;
  return 1;
}

final class CellStyle {
  const CellStyle({
    required this.fg,
    required this.bg,
    this.bold = false,
    this.italic = false,
  });

  final Color fg;
  final Color bg;
  final bool bold;
  final bool italic;

  /// Style with foreground and background exchanged (SGR 7).
  CellStyle get inverted => CellStyle(fg: bg, bg: fg, bold: bold, italic: italic);

  @override
  bool operator ==(Object other) =>
      other is CellStyle &&
      other.fg == fg &&
      other.bg == bg &&
      other.bold == bold &&
      other.italic == italic;

  @override
  int get hashCode => Object.hash(fg, bg, bold, italic);
}

/// One grapheme cluster placed at [col], occupying [width] cells.
final class Cell {
  const Cell({
    required this.col,
    required this.text,
    required this.style,
    this.width = 1,
  });

  final int col;
  final String text;
  final CellStyle style;
  final int width;
}

/// A horizontal span of cells that share one style: paints as one run of text
/// on one background.
final class CellRun {
  const CellRun({
    required this.startCol,
    required this.endCol,
    required this.text,
    required this.style,
  });

  final int startCol;
  final int endCol;
  final String text;
  final CellStyle style;

  bool get isBlank => text.trim().isEmpty;

  @override
  String toString() => 'CellRun($startCol..$endCol, "$text")';
}

/// Merges [cells], in column order, into runs. Adjacent cells with equal style
/// and no gap merge; a gap (or a style change) starts a new run. Blank cells
/// still contribute their spaces so a run's [CellRun.endCol] stays honest.
List<CellRun> buildRuns(Iterable<Cell> cells) {
  final runs = <CellRun>[];
  final buffer = StringBuffer();
  var startCol = -1;
  var nextCol = -1;
  CellStyle? style;

  void flush() {
    if (style == null) return;
    runs.add(CellRun(
      startCol: startCol,
      endCol: nextCol,
      text: buffer.toString(),
      style: style!,
    ));
    buffer.clear();
    style = null;
  }

  for (final cell in cells) {
    if (style != null && (cell.col != nextCol || cell.style != style)) {
      flush();
    }
    if (style == null) {
      startCol = cell.col;
      style = cell.style;
    }
    buffer.write(cell.text);
    nextCol = cell.col + cell.width;
  }
  flush();
  return runs;
}

/// A window of the grid at one instant.
final class TerminalSnapshot {
  const TerminalSnapshot({
    required this.cols,
    required this.topRow,
    required this.version,
    required this.rowsData,
    required this.cursorCol,
    required this.cursorRow,
    required this.cursorVisible,
    required this.background,
    required this.foreground,
  });

  final int cols;

  /// Absolute row of [rowsData]'s first row: 0 is the top of the scrollback.
  final int topRow;

  /// The terminal's change counter when these rows were read, so a painter can
  /// tell a stale layout from a current one.
  final int version;

  final List<List<CellRun>> rowsData;

  /// Cursor cell, its row counted like [topRow], or null without a cursor.
  final int? cursorCol;
  final int? cursorRow;
  final bool cursorVisible;
  final Color background;
  final Color foreground;
}
