import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' show Color;

import 'package:at_native/src/terminal/layout.dart';
import 'package:at_native/src/terminal/palette.dart';
import 'package:at_native/src/terminal/resize_request.dart';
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
    test('a wide grid spans the width', () {
      final layout = layoutTerminal(
        availableWidth: 400,
        cols: 100,
        advancePerEm: 0.6,
        lineHeightPerEm: 1.3,
      );
      expect(layout.cellWidth * 100, closeTo(400, 0.001));
      expect(layout.fontSize, closeTo(6.6667, 0.001));
    });

    test('a tall grid still spans the width, so it scrolls', () {
      final layout = layoutTerminal(
        availableWidth: 400,
        cols: 65,
        advancePerEm: 0.6,
        lineHeightPerEm: 1.3,
      );
      expect(layout.cellWidth * 65, closeTo(400, 0.001));
      // 56 rows need ~747 px; a phone shows ~620 above the input, so it scrolls.
      expect(layout.cellHeight * 56, closeTo(746.67, 0.01));
    });

    test('never exceeds the maximum font size', () {
      final layout = layoutTerminal(
        availableWidth: 4000,
        cols: 10,
        advancePerEm: 0.6,
        lineHeightPerEm: 1.3,
      );
      expect(layout.fontSize, 14);
    });
  });

  group('splitResizeRequests', () {
    Uint8List bytes(String s) => Uint8List.fromList(utf8.encode(s));
    String text(OutputPiece piece) =>
        utf8.decode((piece as OutputBytes).bytes);

    test('splits the bytes around a request, in order', () {
      final pieces = splitResizeRequests(bytes('ab\x1b[8;62;92tcd'));
      expect(pieces, hasLength(3));
      expect(text(pieces[0]), 'ab');
      expect(pieces[1], const ResizeRequest(cols: 92, rows: 62));
      expect(text(pieces[2]), 'cd');
    });

    test('leaves other CSI sequences, including other t reports, alone', () {
      final input = '\x1b[0m\x1b[38;2;1;2;3mx\x1b[18t\x1b[8;0;5t';
      final pieces = splitResizeRequests(bytes(input));
      expect(pieces, hasLength(1));
      expect(text(pieces.single), input);
    });

    test('a request cut across chunks is fed as bytes', () {
      final pieces = splitResizeRequests(bytes('x\x1b[8;62;9'));
      expect(pieces, hasLength(1));
      expect(text(pieces.single), 'x\x1b[8;62;9');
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
 
    group('the app theme (decision BZ)', () {
      tearDown(() => useTerminalPalette(TerminalPalette.light));

      test('light draws --ink-2 on --tile', () {
        expect(terminalBackground, 0xFFF7F6F3);
        expect(terminalForeground, 0xFF2A2A28);
      });

      test('dark draws the dark --ink-2 on the dark --tile, and defaults follow it', () {
        final before = terminalPaletteGeneration;
        useTerminalPalette(TerminalPalette.dark);
        expect(terminalPaletteGeneration, before + 1);
        expect(terminalBackground, 0xFF1B1B19);
        expect(terminalForeground, 0xFFD4D3CE);
        expect(terminalLine, 0xFF33332F);
        expect(resolveStyleColor(0, 0, 0, terminalForeground), 0xFFD4D3CE);
        expect(palette, hasLength(256));
        expect(palette.sublist(0, 16), TerminalPalette.dark.base16);
      });

      test('setting the palette in force again changes nothing', () {
        final before = terminalPaletteGeneration;
        useTerminalPalette(TerminalPalette.light);
        expect(terminalPaletteGeneration, before);
      });
    });
  });
}
