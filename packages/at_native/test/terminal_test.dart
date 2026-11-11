import 'dart:ui' show Color;

import 'package:at_native/src/terminal/layout.dart';
import 'package:at_native/src/terminal/palette.dart';
import 'package:at_native/src/terminal/snapshot.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('cellWidth', () {
    test('ASCII and Latin are one cell', () {
      expect(cellWidth(0x41), 1);
      expect(cellWidth(0x00E9), 1);
      expect(cellWidth(0x2500), 1);
    });

    test('CJK, fullwidth and emoji are two cells', () {
      expect(cellWidth(0x4F60), 2);
      expect(cellWidth(0xFF21), 2);
      expect(cellWidth(0x1F600), 2);
    });
  });

  group('buildRuns', () {
    const plain = CellStyle(fg: Color(0xFF000000), bg: Color(0xFFFFFFFF));
    const inverted = CellStyle(fg: Color(0xFFFFFFFF), bg: Color(0xFF000000));

    test('merges adjacent cells with the same style', () {
      final runs = buildRuns(const <Cell>[
        Cell(col: 0, text: 'h', style: plain),
        Cell(col: 1, text: 'i', style: plain),
      ]);
      expect(runs, hasLength(1));
      expect(runs.single.text, 'hi');
      expect(runs.single.startCol, 0);
      expect(runs.single.endCol, 2);
    });

    test('splits on a style change and on a column gap', () {
      final runs = buildRuns(const <Cell>[
        Cell(col: 0, text: 'a', style: plain),
        Cell(col: 1, text: 'b', style: inverted),
        Cell(col: 3, text: 'c', style: plain),
      ]);
      expect(runs.map((r) => r.text), <String>['a', 'b', 'c']);
      expect(runs[1].startCol, 1);
      expect(runs[2].startCol, 3);
    });

    test('a wide cell advances its run by two columns', () {
      final runs = buildRuns(const <Cell>[
        Cell(col: 0, text: '你', style: plain, width: 2),
        Cell(col: 2, text: 'x', style: plain),
      ]);
      expect(runs.single.endCol, 3);
    });

    test('blank runs keep their spaces so columns stay aligned', () {
      final runs = buildRuns(const <Cell>[
        Cell(col: 0, text: 'a', style: plain),
        Cell(col: 1, text: ' ', style: inverted),
        Cell(col: 2, text: ' ', style: inverted),
      ]);
      expect(runs[1].isBlank, isTrue);
      expect(runs[1].endCol, 3);
      expect(runs[1].text, '  ');
    });
  });

  group('layoutTerminal', () {
    test('fits width when the grid is wide', () {
      final layout = layoutTerminal(
        availableWidth: 400,
        availableHeight: 800,
        cols: 100,
        rows: 40,
        advancePerEm: 0.6,
        lineHeightPerEm: 1.3,
      );
      expect(layout.cellWidth * 100, closeTo(400, 0.001));
      expect(layout.fontSize, closeTo(400 / 100 / 0.6, 0.001));
    });

    test('fits height when the grid is tall', () {
      final layout = layoutTerminal(
        availableWidth: 400,
        availableHeight: 800,
        cols: 20,
        rows: 60,
        advancePerEm: 0.6,
        lineHeightPerEm: 1.3,
      );
      expect(layout.cellHeight * 60, closeTo(800, 0.001));
    });

    test('never exceeds the maximum font size', () {
      final layout = layoutTerminal(
        availableWidth: 4000,
        availableHeight: 4000,
        cols: 10,
        rows: 5,
        advancePerEm: 0.6,
        lineHeightPerEm: 1.3,
      );
      expect(layout.fontSize, 14);
    });
  });

  group('palette', () {
    test('has 256 opaque entries', () {
      expect(palette, hasLength(256));
      expect(palette.every((c) => (c >> 24) & 0xFF == 0xFF), isTrue);
    });

    test('resolves palette, rgb and default colours', () {
      expect(resolveStyleColor(0, 0, 0, 0xFF123456), 0xFF123456);
      expect(resolveStyleColor(1, 1, 0, 0), palette[1]);
      expect(resolveStyleColor(2, 0, 0x102030, 0), 0xFF102030);
    });

    test('the first sixteen are the light base, not pure black and white', () {
      expect(palette[0], isNot(0xFF000000));
      expect(palette[15], isNot(0xFFFFFFFF));
    });
  });
}
