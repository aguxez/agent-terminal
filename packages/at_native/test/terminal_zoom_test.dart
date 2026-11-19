import 'dart:math' as math;

import 'package:at_native/at_native.dart';
import 'package:at_native/src/terminal/double_tap.dart';
import 'package:at_native/src/terminal/layout.dart';
import 'package:at_native/src/terminal/snapshot.dart';
import 'package:at_native/src/terminal/terminal_view.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _style = CellStyle(fg: Color(0xFF000000), bg: Color(0xFFFFFFFF));

/// A pane as wide as the desk left it: [cols] columns, the cursor at [cursorCol]
/// on the live screen's last row.
final class _WideTerminal extends ChangeNotifier implements RawTerminal, SnapshotSource {
  _WideTerminal({this.cols = 120, this.cursorCol = 100});

  @override
  final int cols;

  @override
  final int rows = 10;

  final int cursorCol;

  @override
  int get scrollbackRows => 50;

  @override
  int get totalRows => scrollbackRows + rows;

  @override
  bool get mouseTracking => false;

  @override
  String visibleText() => '';

  @override
  Uint8List encodeKey(RawKey key, {bool ctrl = false, bool alt = false, bool shift = false}) =>
      Uint8List(0);

  @override
  TerminalSnapshot captureWindow({required int firstRow, required int rows}) {
    final top = math.max(0, math.min(firstRow, totalRows - rows));
    final count = math.max(0, math.min(rows, totalRows - top));
    return TerminalSnapshot(
      cols: cols,
      topRow: top,
      version: 0,
      rowsData: <List<CellRun>>[
        for (var i = 0; i < count; i++)
          <CellRun>[CellRun(startCol: 0, endCol: 5, text: 'row ${top + i}', style: _style)],
      ],
      cursorCol: cursorCol,
      cursorRow: totalRows - 1,
      cursorVisible: true,
      background: const Color(0xFFFFFFFF),
      foreground: const Color(0xFF000000),
    );
  }
}

// The test font's advance is one em: 120 columns across 400 px fit at 3.3 px.
const double _width = 400;
const double _height = 300;

Widget _host(RawTerminal terminal, TerminalZoom zoom) => MaterialApp(
      home: Material(
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: _width,
            height: _height,
            child: TerminalView(terminal: terminal, zoom: zoom),
          ),
        ),
      ),
    );

ScrollPosition _sideways(WidgetTester tester) => tester
    .stateList<ScrollableState>(find.byType(Scrollable))
    .firstWhere((s) => s.position.axis == Axis.horizontal)
    .position;

ScrollPosition _down(WidgetTester tester) => tester
    .stateList<ScrollableState>(find.byType(Scrollable))
    .firstWhere((s) => s.position.axis == Axis.vertical)
    .position;

Future<void> _doubleTap(WidgetTester tester, Offset at) async {
  await tester.tapAt(at);
  await tester.pump(const Duration(milliseconds: 80));
  await tester.tapAt(at);
  await tester.pumpAndSettle();
}

void main() {
  group('zoom sizes', () {
    test('a grid too wide to read opens readable; one that fits readable opens fitted', () {
      expect(openingFontSize(3.3), readableFontSize);
      expect(openingFontSize(13), 13);
    });

    test('a pinch stays between the fit and the largest size', () {
      expect(clampZoom(2, 3.3), 3.3);
      expect(clampZoom(40, 3.3), maxZoomFontSize);
      expect(clampZoom(12, 3.3), 12);
    });

    test('a double tap toggles fit and readable, and does nothing when the fit is readable', () {
      expect(toggledFontSize(readableFontSize, 3.3), 3.3);
      expect(toggledFontSize(15, 3.3), 3.3);
      expect(toggledFontSize(3.3, 3.3), readableFontSize);
      expect(toggledFontSize(12, 12), isNull);
    });
  });

  group('DoubleTapWatch', () {
    PointerEvent down(int pointer, Duration at, [Offset where = const Offset(10, 10)]) =>
        PointerDownEvent(pointer: pointer, position: where, timeStamp: at);
    PointerEvent up(int pointer, Duration at, [Offset where = const Offset(10, 10)]) =>
        PointerUpEvent(pointer: pointer, position: where, timeStamp: at);

    test('two quick taps in one place are a double tap, where the second landed', () {
      final watch = DoubleTapWatch();
      expect(watch.handle(down(1, Duration.zero)), isNull);
      expect(watch.handle(up(1, const Duration(milliseconds: 60))), isNull);
      expect(watch.handle(down(2, const Duration(milliseconds: 150))), isNull);
      expect(watch.handle(up(2, const Duration(milliseconds: 200))), const Offset(10, 10));
    });

    test('a second tap after the timeout starts over', () {
      final watch = DoubleTapWatch()
        ..handle(down(1, Duration.zero))
        ..handle(up(1, const Duration(milliseconds: 60)))
        ..handle(down(2, const Duration(milliseconds: 500)));
      expect(watch.handle(up(2, const Duration(milliseconds: 560))), isNull);
    });

    test('a drag is not a tap', () {
      final watch = DoubleTapWatch()
        ..handle(down(1, Duration.zero))
        ..handle(up(1, const Duration(milliseconds: 60)))
        ..handle(down(2, const Duration(milliseconds: 120)));
      expect(watch.handle(up(2, const Duration(milliseconds: 180), const Offset(10, 80))), isNull);
    });

    test('a second finger is a pinch, not a tap', () {
      final watch = DoubleTapWatch()
        ..handle(down(1, Duration.zero))
        ..handle(up(1, const Duration(milliseconds: 60)))
        ..handle(down(2, const Duration(milliseconds: 120)))
        ..handle(down(3, const Duration(milliseconds: 130)))
        ..handle(up(3, const Duration(milliseconds: 170)));
      expect(watch.handle(up(2, const Duration(milliseconds: 180))), isNull);
    });
  });

  testWidgets('a wide pane opens readable, at the bottom, with the cursor in view', (tester) async {
    final zoom = TerminalZoom();
    await tester.pumpWidget(_host(_WideTerminal(), zoom));
    await tester.pump();

    final side = _sideways(tester);
    // 120 columns at 11 px against 400 px: wider than the view, so it pans.
    expect(side.maxScrollExtent, closeTo(120 * readableFontSize - _width, 0.01));
    // Cursor at column 100 sits two thirds across.
    expect(side.pixels, closeTo(100 * readableFontSize - _width * 0.66, 0.01));
    final down = _down(tester);
    expect(down.pixels, down.maxScrollExtent);
  });

  testWidgets('one finger pans sideways', (tester) async {
    await tester.pumpWidget(_host(_WideTerminal(cursorCol: 0), TerminalZoom()));
    await tester.pump();
    expect(_sideways(tester).pixels, 0);

    await tester.dragFrom(const Offset(300, 150), const Offset(-200, 0));
    await tester.pumpAndSettle();

    expect(_sideways(tester).pixels, greaterThan(150));
  });

  testWidgets('a pinch zooms around the fingers and the size is kept', (tester) async {
    final zoom = TerminalZoom();
    await tester.pumpWidget(_host(_WideTerminal(cursorCol: 0), zoom));
    await tester.pump();
    final side = _sideways(tester);
    final down = _down(tester);
    const focal = Offset(100, 150);
    // The content under the fingers, in ems, before the pinch.
    final em = Offset(side.pixels + focal.dx, down.pixels + focal.dy) / readableFontSize;

    zoom.pinchStart();
    zoom.pinchUpdate(1.2, focal);
    await tester.pump();
    zoom.pinchEnd();

    expect(zoom.fontSize, closeTo(readableFontSize * 1.2, 0.001));
    expect(zoom.fitted, isFalse);
    final after = Offset(side.pixels + focal.dx, down.pixels + focal.dy) / zoom.fontSize!;
    expect(after.dx, closeTo(em.dx, 0.01));
    expect(after.dy, closeTo(em.dy, 0.01));

    // The same zoom reopens the pane at that size.
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(_host(_WideTerminal(cursorCol: 0), zoom));
    await tester.pump();
    expect(_sideways(tester).maxScrollExtent, closeTo(120 * readableFontSize * 1.2 - _width, 0.01));
  });

  testWidgets('a pinch stops at the fit and at the largest size', (tester) async {
    final zoom = TerminalZoom();
    await tester.pumpWidget(_host(_WideTerminal(cursorCol: 0), zoom));
    await tester.pump();

    zoom
      ..pinchStart()
      ..pinchUpdate(0.05, const Offset(100, 100))
      ..pinchEnd();
    await tester.pump();
    expect(zoom.fitted, isTrue);
    expect(_sideways(tester).maxScrollExtent, 0);

    zoom
      ..pinchStart()
      ..pinchUpdate(50, const Offset(100, 100))
      ..pinchEnd();
    await tester.pump();
    expect(zoom.fontSize, maxZoomFontSize);
  });

  testWidgets('held at the largest size, moving fingers still pan', (tester) async {
    final zoom = TerminalZoom();
    await tester.pumpWidget(_host(_WideTerminal(cursorCol: 0), zoom));
    await tester.pump();
    zoom
      ..pinchStart()
      ..pinchUpdate(50, const Offset(200, 150));
    await tester.pump();
    final before = _sideways(tester).pixels;

    zoom.pinchUpdate(50, const Offset(100, 150));
    await tester.pump();
    zoom.pinchEnd();

    expect(zoom.fontSize, maxZoomFontSize);
    expect(_sideways(tester).pixels, closeTo(before + 100, 0.01));
  });

  testWidgets('a double tap toggles fit and readable', (tester) async {
    final zoom = TerminalZoom();
    await tester.pumpWidget(_host(_WideTerminal(cursorCol: 0), zoom));
    await tester.pump();

    await _doubleTap(tester, const Offset(200, 150));
    expect(zoom.fitted, isTrue);
    expect(_sideways(tester).maxScrollExtent, 0);

    await _doubleTap(tester, const Offset(200, 150));
    expect(zoom.fontSize, readableFontSize);
    expect(zoom.fitted, isFalse);
  });

  testWidgets('a pane that fits readable opens fitted and a double tap leaves it', (tester) async {
    final zoom = TerminalZoom();
    await tester.pumpWidget(_host(_WideTerminal(cols: 30, cursorCol: 0), zoom));
    await tester.pump();
    expect(_sideways(tester).maxScrollExtent, 0);

    await _doubleTap(tester, const Offset(200, 150));
    expect(zoom.fontSize, isNull);
    expect(_sideways(tester).maxScrollExtent, 0);
  });

  testWidgets('reduced motion: a double tap zooms at once', (tester) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final zoom = TerminalZoom();
    await tester.pumpWidget(_host(_WideTerminal(cursorCol: 0), zoom));
    await tester.pump();

    await tester.tapAt(const Offset(200, 150));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tapAt(const Offset(200, 150));
    await tester.pump();

    expect(zoom.fitted, isTrue);
  });
}
