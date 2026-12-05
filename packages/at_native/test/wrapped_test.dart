import 'dart:ui';

import 'package:at_native/src/terminal/selection.dart';
import 'package:at_native/src/terminal/snapshot.dart';
import 'package:at_native/src/terminal/wrapped.dart';
import 'package:flutter_test/flutter_test.dart';

const black = Color(0xFF000000);
const white = Color(0xFFFFFFFF);
const style = CellStyle(fg: black, bg: white);

WrappedGrid wrap(String text, int columns, {int? cursor}) => WrappedGrid(
      TerminalSnapshot(
        cols: 120,
        topRow: 0,
        version: 1,
        rowsData: [buildRuns([
          for (var i = 0; i < text.length; i++) Cell(col: i, text: text[i], style: style),
        ])],
        cursorCol: cursor,
        cursorRow: cursor == null ? null : 0,
        cursorVisible: cursor != null,
        background: white,
        foreground: black,
      ), columns);

void main() {
  test('long rows wrap, dropping trailing padding rather than adding blank rows', () {
    final grid = wrap('abcdefghij          ', 4);
    expect(grid.rows.map((r) => r.map((run) => run.text).join()), ['abcd', 'efgh', 'ij']);
    expect(grid.window(0, 10).cols, 4);
  });

  test('copy across local wraps preserves the source line', () {
    final grid = wrap('abcdefghijkl', 4);
    expect(grid.copy(GridSelection(const GridPoint(0, 2), const GridPoint(2, 1))), 'cdefghij');
  });

  test('cursor in trailing whitespace extends the display and maps back for mouse input', () {
    final grid = wrap('abc', 4, cursor: 10);
    expect(grid.rows.length, 3);
    final window = grid.window(0, 10);
    expect((window.cursorRow, window.cursorCol), (2, 2));
    expect(grid.sourcePoint(const GridPoint(2, 2)), const GridPoint(0, 10));
  });

  test('wide glyphs at a wrap boundary keep their style and both cells together', () {
    const red = CellStyle(fg: Color(0xFFFF0000), bg: white, bold: true);
    final grid = WrappedGrid(TerminalSnapshot(
      cols: 8, topRow: 0, version: 1,
      rowsData: [buildRuns([
        const Cell(col: 0, text: 'a', style: style),
        const Cell(col: 1, text: 'b', style: style),
        const Cell(col: 2, text: 'c', style: style),
        const Cell(col: 3, text: '界', width: 2, style: red),
        const Cell(col: 5, text: 'e\u0301', style: style),
      ])],
      cursorCol: null, cursorRow: null, cursorVisible: false,
      background: white, foreground: black,
    ), 4);
    expect(grid.rows[0].single.text, 'abc');
    expect(grid.rows[1].map((r) => r.text).join(), '界e\u0301');
    expect(grid.rows[1].first.style, red);
    expect(grid.sourcePoint(const GridPoint(1, 0)), const GridPoint(0, 3));
    expect(grid.copy(GridSelection(const GridPoint(0, 0), const GridPoint(1, 2))), 'abc界e\u0301');
  });

  test('empty source rows retain a display row', () {
    expect(wrap('', 4).rows, [<Object>[]]);
  });
}
