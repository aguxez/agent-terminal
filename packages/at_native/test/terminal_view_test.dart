import 'dart:math' as math;
import 'dart:typed_data';

import 'package:at_native/at_native.dart';
import 'package:at_native/src/terminal/snapshot.dart';
import 'package:at_native/src/terminal/terminal_view.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// A terminal with a history of numbered rows and nothing else, so a test can
/// say which rows the view asked to draw.
final class _FakeTerminal extends ChangeNotifier
    implements RawTerminal, SnapshotSource {
  @override
  final int cols = 40;

  @override
  final int rows = 10;

  int scrollback = 100;
  bool mouse = false;
  int version = 0;

  int? lastFirstRow;
  int? lastRows;
  final sent = <int>[];

  @override
  int get scrollbackRows => scrollback;

  @override
  int get totalRows => scrollback + rows;

  @override
  bool get mouseTracking => mouse;

  void grow(int lines) {
    scrollback += lines;
    version++;
    notifyListeners();
  }

  /// herdr's history was rewritten: the scrollback is replaced wholesale.
  void rewrite(int lines) {
    scrollback = lines;
    version++;
    notifyListeners();
  }

  void trackMouse(bool on) {
    mouse = on;
    version++;
    notifyListeners();
  }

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
    lastFirstRow = firstRow;
    lastRows = rows;
    final top = firstRow < 0 ? 0 : math.min(firstRow, scrollback);
    final count = math.max(0, math.min(rows, totalRows - top));
    return TerminalSnapshot(
      cols: cols,
      topRow: top,
      version: version,
      rowsData: <List<CellRun>>[
        for (var i = 0; i < count; i++) _row(top + i),
      ],
      cursorCol: 0,
      cursorRow: totalRows - 1,
      cursorVisible: true,
      background: const Color(0xFFFFFFFF),
      foreground: const Color(0xFF000000),
    );
  }

  List<CellRun> _row(int absolute) => <CellRun>[
        CellRun(
          startCol: 0,
          endCol: 6,
          text: 'row $absolute',
          style: const CellStyle(fg: Color(0xFF000000), bg: Color(0xFFFFFFFF)),
        ),
      ];
}

Widget _host(Widget child) => Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: SizedBox(width: 400, height: 200, child: child),
      ),
    );

void main() {
  testWidgets('opens on the live screen with the history above it', (tester) async {
    final terminal = _FakeTerminal();
    await tester.pumpWidget(_host(TerminalView(terminal: terminal)));
    await tester.pump();

    expect(terminal.lastFirstRow, isNotNull);
    expect(
      terminal.lastFirstRow! + terminal.lastRows!,
      greaterThanOrEqualTo(terminal.totalRows),
      reason: 'the window ends with the live screen',
    );
  });

  testWidgets('one finger drags through the whole history', (tester) async {
    final terminal = _FakeTerminal();
    await tester.pumpWidget(_host(TerminalView(terminal: terminal)));
    await tester.pump();
    final atBottom = terminal.lastFirstRow!;

    // A finger moving down walks back into the history.
    await tester.drag(find.byType(TerminalView), const Offset(0, 120));
    await tester.pump();

    expect(terminal.lastFirstRow, lessThan(atBottom));
    expect(
      terminal.lastFirstRow! + terminal.lastRows!,
      lessThan(terminal.totalRows),
      reason: 'the live screen is off the bottom of the view',
    );
  });

  testWidgets('scrolled up, new output leaves the rows on screen alone',
      (tester) async {
    final terminal = _FakeTerminal();
    await tester.pumpWidget(_host(TerminalView(terminal: terminal)));
    await tester.pump();
    await tester.drag(find.byType(TerminalView), const Offset(0, 120));
    await tester.pump();
    final parked = terminal.lastFirstRow;

    terminal.grow(5);
    await tester.pump();

    expect(terminal.lastFirstRow, parked);
  });

  testWidgets('at the bottom, new output keeps the view at the bottom',
      (tester) async {
    final terminal = _FakeTerminal();
    await tester.pumpWidget(_host(TerminalView(terminal: terminal)));
    await tester.pump();

    terminal.grow(5);
    await tester.pump();
    await tester.pump();

    expect(
      terminal.lastFirstRow! + terminal.lastRows!,
      greaterThanOrEqualTo(terminal.totalRows),
    );
  });

  testWidgets('a rewritten history clamps, then follows its new output',
      (tester) async {
    final terminal = _FakeTerminal();
    await tester.pumpWidget(_host(TerminalView(terminal: terminal)));
    await tester.pump();
    await tester.drag(find.byType(TerminalView), const Offset(0, 120));
    await tester.pump();

    terminal.rewrite(4);
    await tester.pump();
    await tester.pump();
    expect(
      terminal.lastFirstRow! + terminal.lastRows!,
      greaterThanOrEqualTo(terminal.totalRows),
      reason: 'the window was clamped to the shorter history',
    );

    terminal.grow(6);
    await tester.pump();
    await tester.pump();
    expect(
      terminal.lastFirstRow! + terminal.lastRows!,
      greaterThanOrEqualTo(terminal.totalRows),
      reason: 'the view follows the live screen again',
    );
  });

  testWidgets('a mouse-tracking program gets the wheel, not the scroll',
      (tester) async {
    final terminal = _FakeTerminal()..trackMouse(true);
    await tester.pumpWidget(_host(TerminalView(
      terminal: terminal,
      onSend: (bytes) => terminal.sent.addAll(bytes),
    )));
    await tester.pump();
    final before = terminal.lastFirstRow;

    // The finger moves down: wheel up, as a phone scrolls naturally.
    final gesture = await tester.startGesture(tester.getCenter(find.byType(TerminalView)));
    for (var i = 0; i < 6; i++) {
      await gesture.moveBy(const Offset(0, 10));
      await tester.pump();
    }
    await gesture.up();
    await tester.pump();

    expect(terminal.sent, isNotEmpty);
    expect(
      String.fromCharCodes(terminal.sent),
      startsWith('\x1b[<64;'),
      reason: 'wheel up at the cell under the finger',
    );
    expect(terminal.lastFirstRow, before, reason: 'the view did not scroll');
  });

  testWidgets('without mouse tracking a drag never sends anything',
      (tester) async {
    final terminal = _FakeTerminal();
    await tester.pumpWidget(_host(TerminalView(
      terminal: terminal,
      onSend: (bytes) => terminal.sent.addAll(bytes),
    )));
    await tester.pump();

    await tester.drag(find.byType(TerminalView), const Offset(0, 120));
    await tester.pump();

    expect(terminal.sent, isEmpty);
  });
}
