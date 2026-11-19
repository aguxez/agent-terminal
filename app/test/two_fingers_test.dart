import 'package:agent_terminal/screens/two_fingers.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// Two fingers on a box that reports which gesture [TwoFingers] decided on.
Future<List<String>> _decide(
  WidgetTester tester, {
  required Offset a,
  required Offset b,
  bool canZoom = true,
}) async {
  final seen = <String>[];
  await tester.pumpWidget(Directionality(
    textDirection: TextDirection.ltr,
    child: RawGestureDetector(
      behavior: HitTestBehavior.opaque,
      gestures: {
        TwoFingers: GestureRecognizerFactoryWithHandlers<TwoFingers>(
          TwoFingers.new,
          (r) => r
            ..canZoom = canZoom
            ..onZoomStart = (() => seen.add('zoom'))
            ..onSideStart = (() => seen.add('side'))
            ..onSwipeStart = (() => seen.add('up')),
        ),
      },
      child: const SizedBox.expand(),
    ),
  ));
  final first = await tester.createGesture(pointer: 1);
  final second = await tester.createGesture(pointer: 2);
  await first.down(const Offset(150, 300));
  await second.down(const Offset(250, 300));
  for (var i = 0; i < 10; i++) {
    await first.moveBy(a / 10);
    await second.moveBy(b / 10);
  }
  await first.up();
  await second.up();
  return seen;
}

void main() {
  testWidgets('fingers spreading apart zoom, even when one of them does all the moving', (tester) async {
    expect(await _decide(tester, a: const Offset(-30, 0), b: const Offset(30, 0)), ['zoom']);
    expect(await _decide(tester, a: Offset.zero, b: const Offset(40, 0)), ['zoom']);
  });

  testWidgets('a pinch drifting along its midpoint more than it spreads is not a zoom', (tester) async {
    expect(await _decide(tester, a: const Offset(-24, 0), b: const Offset(-12, 0)), ['side']);
  });

  testWidgets('both fingers sideways switch views, both up open the switcher', (tester) async {
    expect(await _decide(tester, a: const Offset(-40, 4), b: const Offset(-40, 4)), ['side']);
    expect(await _decide(tester, a: const Offset(4, -40), b: const Offset(4, -40)), ['up']);
    expect(await _decide(tester, a: const Offset(0, 40), b: const Offset(0, 40)), isEmpty);
  });

  testWidgets('where nothing zooms (zen), a pinch is nothing, not a switch', (tester) async {
    expect(await _decide(tester, a: const Offset(-30, 0), b: const Offset(30, 0), canZoom: false), isEmpty);
  });
}
