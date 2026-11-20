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
  _WideTerminal({this.cols = 120, this.rows = 10, this.cursorCol = 100, this.mouse = false});

  final bool mouse;

  @override
  final int cols;

  @override
  final int rows;

  final int cursorCol;

  @override
  int get scrollbackRows => mouse ? 0 : 50;

  @override
  int get totalRows => scrollbackRows + rows;

  @override
  bool get mouseTracking => mouse;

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
          <CellRun>[CellRun(startCol: 0, endCol: cols, text: 'x' * cols, style: _style)],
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

Widget _host(
  RawTerminal terminal,
  TerminalZoom zoom, {
  ValueChanged<Uint8List>? onSend,
  void Function(int, int)? onResize,
}) => MaterialApp(
      home: Material(
        child: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: _width,
            height: _height,
            child: TerminalView(terminal: terminal, zoom: zoom, onSend: onSend, onResize: onResize),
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

  testWidgets('phone-owned zoom resizes on release without sideways scrolling', (tester) async {
    final zoom = TerminalZoom();
    final sizes = <(int, int)>[];
    await tester.pumpWidget(_host(_WideTerminal(), zoom, onResize: (cols, rows) {
      sizes.add((cols, rows));
    }));
    expect(sizes, hasLength(1));
    final initial = sizes.single;
    expect(
      tester.stateList<ScrollableState>(find.byType(Scrollable)).map((state) => state.position.axis),
      everyElement(Axis.vertical),
    );

    zoom.pinchStart();
    zoom.pinchUpdate(1.35, const Offset(180, 130));
    await tester.pump();
    expect(sizes, [initial]);

    zoom.pinchEnd();
    await tester.pump();
    expect(sizes, hasLength(2));
    expect(sizes.last.$1, lessThan(initial.$1));

    await _doubleTap(tester, const Offset(180, 130));
    expect(sizes, hasLength(3));
    expect(sizes.last, initial);
  });

  testWidgets('a phone-sized mouse screen sends swipes without moving the live grid', (tester) async {
    final zoom = TerminalZoom();
    final sent = <int>[];
    await tester.pumpWidget(_host(
      _WideTerminal(cols: 30, rows: 44, cursorCol: 0, mouse: true),
      zoom,
      onResize: (_, _) {},
      onSend: sent.addAll,
    ));
    await tester.pump();
    final down = _down(tester);
    expect(down.pixels, down.maxScrollExtent);

    Future<void> swipe(Offset delta, int button) async {
      final before = down.pixels;
      sent.clear();
      await tester.dragFrom(const Offset(100, 150), delta);
      await tester.pumpAndSettle();
      expect(String.fromCharCodes(sent), contains('\x1b[<$button;'));
      expect(down.pixels, before);
    }

    await swipe(const Offset(0, 80), 64);

    zoom
      ..pinchStart()
      ..pinchUpdate(1.3, const Offset(100, 150))
      ..pinchEnd();
    await tester.pumpAndSettle();
    expect(down.pixels, down.maxScrollExtent);
    await swipe(const Offset(0, -80), 65);
  });

  testWidgets('a wide pane opens readable and wrapped at the bottom', (tester) async {
    final zoom = TerminalZoom();
    await tester.pumpWidget(_host(_WideTerminal(), zoom));
    await tester.pump();

    final side = _sideways(tester);
    // Desktop rows wrap locally at a readable size.
    expect(side.maxScrollExtent, 0);
    // Cursor placement never requires horizontal scrolling.
    expect(side.pixels, 0);
    final down = _down(tester);
    expect(down.pixels, down.maxScrollExtent);
  });

  testWidgets('one finger cannot pan the wrapped terminal sideways', (tester) async {
    await tester.pumpWidget(_host(_WideTerminal(cursorCol: 0), TerminalZoom()));
    await tester.pump();
    expect(_sideways(tester).pixels, 0);

    await tester.dragFrom(const Offset(300, 150), const Offset(-200, 0));
    await tester.pumpAndSettle();

    expect(_sideways(tester).pixels, 0);
    expect(_sideways(tester).maxScrollExtent, 0);
  });

  testWidgets('a wrapped mouse screen scrolls locally before sending source coordinates', (tester) async {
    final sent = <int>[];
    await tester.pumpWidget(_host(_WideTerminal(mouse: true), TerminalZoom(),
        onSend: sent.addAll));
    await tester.pump();
    final down = _down(tester);
    final before = down.pixels;
    await tester.dragFrom(const Offset(100, 100), const Offset(0, 60));
    await tester.pump();
    expect(down.pixels, lessThan(before));
    expect(sent, isEmpty, reason: 'the wrapped local screen still has rows above');

    down.jumpTo(0);
    await tester.pump();
    final gesture = await tester.startGesture(const Offset(20, 110));
    for (var i = 0; i < 6; i++) {
      await gesture.moveBy(const Offset(0, 10));
      await tester.pump();
    }
    await gesture.up();
    final report = RegExp(r'\x1b\[<64;(\d+);(\d+)M').firstMatch(String.fromCharCodes(sent));
    expect(report, isNotNull);
    expect(int.parse(report!.group(1)!), greaterThan(36),
        reason: 'the pointer is on a continuation row of the original desktop line');
    expect(int.parse(report.group(2)!), lessThanOrEqualTo(10));
  });

  testWidgets('a pinch zooms around the fingers and the size is kept', (tester) async {
    final zoom = TerminalZoom();
    await tester.pumpWidget(_host(_WideTerminal(cursorCol: 0), zoom));
    await tester.pump();
    final side = _sideways(tester);
    final down = _down(tester);
    const focal = Offset(100, 150);
    // Reflow keeps the view within its vertical scroll range.


    zoom.pinchStart();
    zoom.pinchUpdate(1.2, focal);
    await tester.pump();
    zoom.pinchEnd();

    expect(zoom.fontSize, closeTo(readableFontSize * 1.2, 0.001));
    expect(zoom.fitted, isFalse);

    expect(side.maxScrollExtent, 0);
    expect(down.pixels, greaterThanOrEqualTo(0));

    // The same zoom reopens the pane at that size.
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(_host(_WideTerminal(cursorCol: 0), zoom));
    await tester.pump();
    expect(_sideways(tester).maxScrollExtent, 0);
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

  testWidgets('held at the largest size, moving fingers keeps horizontal wrapping', (tester) async {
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
    expect(_sideways(tester).pixels, before);
    expect(_sideways(tester).maxScrollExtent, 0);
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
