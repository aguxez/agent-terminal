import 'dart:math' as math;

import 'package:at_native/at_native.dart';
import 'package:at_native/src/terminal/selection.dart';
import 'package:at_native/src/terminal/snapshot.dart';
import 'package:at_native/src/terminal/terminal_view.dart';
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _style = CellStyle(fg: Color(0xFF000000), bg: Color(0xFFFFFFFF));

/// A terminal whose every row reads `row <n>` and whose live screen's last
/// row reads `$ echo hello world`.
final class _FakeTerminal extends ChangeNotifier
    implements RawTerminal, SnapshotSource {
  @override
  final int cols = 40;

  @override
  final int rows = 10;

  int scrollback = 100;
  bool mouse = false;
  final sent = <int>[];

  @override
  int get scrollbackRows => scrollback;

  @override
  int get totalRows => scrollback + rows;

  @override
  bool get mouseTracking => mouse;

  @override
  String visibleText() => '';

  @override
  Uint8List encodeKey(
    RawKey key, {
    bool ctrl = false,
    bool alt = false,
    bool shift = false,
  }) =>
      Uint8List(0);

  @override
  TerminalSnapshot captureWindow({required int firstRow, required int rows}) {
    // As planRowWindow does: a window is pulled back only as far as it must
    // to end on the live screen's last row.
    final top = math.max(0, math.min(firstRow, totalRows - rows));
    final count = math.max(0, math.min(rows, totalRows - top));
    return TerminalSnapshot(
      cols: cols,
      topRow: top,
      version: 0,
      rowsData: <List<CellRun>>[
        for (var i = 0; i < count; i++) _row(top + i),
      ],
      cursorCol: 0,
      cursorRow: totalRows - 1,
      cursorVisible: false,
      background: const Color(0xFFFFFFFF),
      foreground: const Color(0xFF000000),
    );
  }

  List<CellRun> _row(int absolute) {
    final text = absolute == totalRows - 1 ? r'$ echo hello world' : 'row $absolute';
    return <CellRun>[
      CellRun(startCol: 0, endCol: text.length, text: text, style: _style),
    ];
  }
}

// The test font's advance is one em, so 40 columns across 400 px are 10 px
// wide at a 10 px font, and rows are 1.3 of it.
const double _width = 400;
const double _height = 200;
const double _cw = 10;
const double _ch = 13;

Widget _host(_FakeTerminal terminal) => MaterialApp(
      home: Material(
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: _width,
            height: _height,
            child: TerminalView(
              terminal: terminal,
              onSend: (bytes) => terminal.sent.addAll(bytes),
              // The cell sizes below are the width fitted to the columns.
              zoom: TerminalZoom()..fitted = true,
            ),
          ),
        ),
      ),
    );

/// The middle of [col] on the row [up] rows above the view's last one.
Offset _cell(int col, {int up = 0}) =>
    Offset(col * _cw + _cw / 2, _height - _ch / 2 - up * _ch);

List<String> _clipboard(WidgetTester tester) {
  final copied = <String>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'Clipboard.setData') {
        final args = call.arguments as Map<Object?, Object?>;
        copied.add(args['text'] as String);
      }
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null),
  );
  return copied;
}

Future<void> _hold(WidgetTester tester, Offset at, {Offset? dragTo}) async {
  final gesture = await tester.startGesture(at);
  await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
  if (dragTo != null) {
    await gesture.moveTo(dragTo);
    await tester.pump();
  }
  await gesture.up();
  await tester.pumpAndSettle();
}

void main() {
  group('rowCells', () {
    test('places each grapheme on its column and leaves a wide tail empty', () {
      final cells = rowCells(<CellRun>[
        const CellRun(startCol: 0, endCol: 3, text: '中a', style: _style),
        const CellRun(startCol: 5, endCol: 7, text: 'e\u0301b', style: _style),
      ], 8);
      expect(cells, <String?>['中', '', 'a', null, null, 'e\u0301', 'b', null]);
    });
  });

  group('wordAt', () {
    final cells = rowCells(<CellRun>[
      const CellRun(startCol: 0, endCol: 11, text: 'ls -la /tmp', style: _style),
    ], 20);

    test('takes the run of non-blank cells around the column', () {
      final word = wordAt(cells, 3, 8);
      expect(word.start, const GridPoint(3, 7));
      expect(word.end, const GridPoint(3, 10));
    });

    test('a blank cell is a word of its own', () {
      final word = wordAt(cells, 3, 15);
      expect(word.start, const GridPoint(3, 15));
      expect(word.end, const GridPoint(3, 15));
    });
  });

  test('selectedText joins rows and drops trailing blanks', () {
    final rows = <int, List<String?>>{
      4: rowCells(<CellRun>[
        const CellRun(startCol: 0, endCol: 8, text: 'first   ', style: _style),
      ], 10),
      5: rowCells(<CellRun>[
        const CellRun(startCol: 0, endCol: 6, text: 'second', style: _style),
      ], 10),
    };
    final text = selectedText(
      GridSelection(const GridPoint(5, 2), const GridPoint(4, 1)),
      10,
      (row) => rows[row] ?? const <String?>[],
    );
    expect(text, 'irst\nsec');
  });

  testWidgets('a hold selects the word under the finger and Copy copies it',
      (tester) async {
    final copied = _clipboard(tester);
    final terminal = _FakeTerminal();
    await tester.pumpWidget(_host(terminal));
    await tester.pump();

    await _hold(tester, _cell(8));

    expect(find.text('Copy'), findsOneWidget);
    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();

    expect(copied, <String>['hello']);
    expect(find.text('Copy'), findsNothing, reason: 'copying ends the selection');
  });

  testWidgets('dragging after the hold extends the selection across rows',
      (tester) async {
    final copied = _clipboard(tester);
    final terminal = _FakeTerminal();
    await tester.pumpWidget(_host(terminal));
    await tester.pump();

    await _hold(tester, _cell(1, up: 1), dragTo: _cell(11));
    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();

    expect(copied, <String>['row 108\n\$ echo hello']);
  });

  testWidgets('the end handle moves the selection end', (tester) async {
    final copied = _clipboard(tester);
    final terminal = _FakeTerminal();
    await tester.pumpWidget(_host(terminal));
    await tester.pump();

    await _hold(tester, _cell(3));
    final handle = find.byKey(const ValueKey<String>('raw-selection-end'));
    expect(handle, findsOneWidget);
    await tester.drag(handle, const Offset(_cw * 6, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();

    expect(copied, <String>['echo hello']);
  });

  testWidgets('a tap clears the selection', (tester) async {
    final terminal = _FakeTerminal();
    await tester.pumpWidget(_host(terminal));
    await tester.pump();

    await _hold(tester, _cell(3));
    expect(find.text('Copy'), findsOneWidget);

    await tester.tapAt(const Offset(_width / 2, 20));
    await tester.pumpAndSettle();

    expect(find.text('Copy'), findsNothing);
    expect(find.byKey(const ValueKey<String>('raw-selection-end')), findsNothing);
  });

  testWidgets('a mouse-tracking program still lets a hold copy, and gets no wheel',
      (tester) async {
    final copied = _clipboard(tester);
    final terminal = _FakeTerminal()..mouse = true;
    await tester.pumpWidget(_host(terminal));
    await tester.pump();

    await _hold(tester, _cell(14));
    await tester.tap(find.text('Copy'));
    await tester.pumpAndSettle();

    expect(copied, <String>['world']);
    expect(terminal.sent, isEmpty, reason: 'selecting is local to the phone');
  });
}
