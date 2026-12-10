import 'package:redil/design/tokens.dart';
import 'package:redil/screens/level_route.dart';
import 'package:redil/screens/page_turn.dart';
import 'package:redil/screens/surface.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// How many user gestures the navigator was told began and ended.
final class _Gestures extends NavigatorObserver {
  var started = 0;
  var stopped = 0;

  @override
  void didStartUserGesture(Route<dynamic> route, Route<dynamic>? previousRoute) => started++;

  @override
  void didStopUserGesture() => stopped++;
}

/// Home and a level as the app builds them, with the level holding one wide
/// code block, so a swipe's every rule runs on the real route.
class _Rig {
  _Rig({this.still = false});

  final bool still;
  final navigator = GlobalKey<NavigatorState>();
  final gestures = _Gestures();
  var rowTaps = 0;

  Widget build() => MaterialApp(
    navigatorKey: navigator,
    navigatorObservers: [gestures],
    home: Material(
      color: AtColors.bg,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: open,
        child: const Center(child: Text('home')),
      ),
    ),
  );

  void open() => navigator.currentState!.push(_route());

  LevelRoute _route() => LevelRoute(
      still: still,
      page: (context) => Material(
        color: AtColors.bg,
        child: SurfaceZone(
          dir: 1,
          allow: (at) => !scrollsBack(at, viewId: View.of(context).viewId),
          begin: () => SurfaceHandle.of(context)!.swipeAway(),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('level'),
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => rowTaps++,
                child: const SizedBox(key: ValueKey('row'), height: 50, width: 300, child: Text('row')),
              ),
              SizedBox(
                key: const ValueKey('code'),
                height: 60,
                child: SwipeScroll(child: Container(width: 2000, height: 40, color: AtColors.tile)),
              ),
              const Expanded(child: SizedBox.expand()),
            ],
          ),
        ),
      ),
      );

  bool get inLevel => navigator.currentState?.canPop() ?? false;
}

void _window(WidgetTester tester, {Size size = const Size(412, 800)}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// Where the level's left edge is.
double _levelX(WidgetTester tester) => tester.getTopLeft(find.text('level')).dx;

/// A finger down at [from], moved [by] px sideways in steps and not yet lifted.
Future<TestGesture> _hold(WidgetTester tester, Offset from, double by) async {
  final finger = await tester.startGesture(from);
  for (var i = 1; i <= 10; i++) {
    await finger.moveBy(Offset(by / 10, 0));
    await tester.pump(const Duration(milliseconds: 16));
  }
  return finger;
}

void main() {
  group('the swipe rule', () {
    test('a swipe lands past 40% of the way or on a flick of 0.5 px/ms', () {
      expect(surfaceLands(share: 0.39, velocity: 0), isFalse);
      expect(surfaceLands(share: 0.4, velocity: 0), isTrue);
      expect(surfaceLands(share: 0.1, velocity: 499), isFalse);
      expect(surfaceLands(share: 0.1, velocity: 500), isTrue);
      expect(surfaceLands(share: 0.1, velocity: -900), isFalse, reason: 'a flick the other way is not a flick');
    });

    test('the first 8px lock the axis: along the swipe, or left to others', () {
      expect(lockSwipe(const Offset(-7, 3), dir: -1), SwipeAxis.undecided);
      expect(lockSwipe(const Offset(-8, 3), dir: -1), SwipeAxis.along);
      expect(lockSwipe(const Offset(8, 3), dir: -1), SwipeAxis.other, reason: 'the wrong way');
      expect(lockSwipe(const Offset(-5, 9), dir: -1), SwipeAxis.other, reason: 'more down than across');
      expect(lockSwipe(const Offset(9, -2), dir: 1), SwipeAxis.along);
      expect(lockSwipe(const Offset(-9, -2), dir: 1), SwipeAxis.other);
    });

    test('the swipe shares page_turn.dart\'s numbers', () {
      expect(sideArmAt, 0.4);
      expect(sideFlick, 500.0);
    });
  });

  group('a level back to Home', () {
    Future<_Rig> inLevel(WidgetTester tester, {bool still = false}) async {
      _window(tester);
      final rig = _Rig(still: still);
      await tester.pumpWidget(rig.build());
      await tester.tap(find.text('home'));
      await tester.pumpAndSettle();
      expect(rig.inLevel, isTrue);
      return rig;
    }

    testWidgets('from anywhere in the log, not only the edge: past the tick it returns', (tester) async {
      final ticks = <Object?>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'HapticFeedback.vibrate') ticks.add(call.arguments);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      final rig = await inLevel(tester);
      final finger = await _hold(tester, const Offset(200, 500), 200);
      expect(ticks, ['HapticFeedbackType.selectionClick'], reason: 'once, as it crossed 40%');
      expect(_levelX(tester), closeTo(200, 1));
      await finger.up();
      await tester.pumpAndSettle();
      expect(rig.inLevel, isFalse);
      expect(find.text('home'), findsOneWidget);
    });

    testWidgets('a short swipe springs back to the level', (tester) async {
      final rig = await inLevel(tester);
      final finger = await _hold(tester, const Offset(100, 500), 90);
      await finger.up();
      await tester.pumpAndSettle();
      expect(rig.inLevel, isTrue);
      expect(_levelX(tester), 0);
    });

    testWidgets('a flick right returns', (tester) async {
      final rig = await inLevel(tester);
      await tester.fling(find.text('level'), const Offset(60, 0), 1500, warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(rig.inLevel, isFalse);
    });

    testWidgets('a mouse drag right selects, it does not return', (tester) async {
      final rig = await inLevel(tester);
      await tester.dragFrom(const Offset(100, 500), const Offset(250, 0), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      expect(rig.inLevel, isTrue);
      expect(_levelX(tester), 0);
    });

    testWidgets('a swipe left in a level does nothing', (tester) async {
      final rig = await inLevel(tester);
      await tester.dragFrom(const Offset(300, 500), const Offset(-200, 0));
      await tester.pumpAndSettle();
      expect(rig.inLevel, isTrue);
      expect(_levelX(tester), 0);
    });

    testWidgets('a code block that can still scroll back keeps the swipe, then gives it up', (tester) async {
      final rig = await inLevel(tester);
      final code = find.byKey(const ValueKey('code'));

      await tester.drag(code, const Offset(-300, 0));
      await tester.pumpAndSettle();
      expect(rig.inLevel, isTrue);

      await tester.drag(code, const Offset(100, 0));
      await tester.pumpAndSettle();
      expect(rig.inLevel, isTrue, reason: 'it scrolled back 100 of its 300 instead');
      expect(_levelX(tester), 0);

      await tester.drag(code, const Offset(300, 0));
      await tester.pumpAndSettle();
      expect(rig.inLevel, isTrue, reason: 'this one scrolled it home');

      await tester.fling(code, const Offset(120, 0), 1500);
      await tester.pumpAndSettle();
      expect(rig.inLevel, isFalse, reason: 'at its start the swipe is the surface\'s');
    });

    testWidgets('reduced motion: it lands at once', (tester) async {
      final rig = await inLevel(tester, still: true);
      final finger = await _hold(tester, const Offset(100, 500), 220);
      await finger.up();
      await tester.pump();
      expect(rig.inLevel, isFalse);
    });
  });

  group('a finger held on the route', () {
    testWidgets('a system back that removes it hands the navigator its gesture back', (tester) async {
      _window(tester);
      final rig = _Rig();
      await tester.pumpWidget(rig.build());
      await tester.tap(find.text('home'));
      await tester.pumpAndSettle();
      expect(rig.inLevel, isTrue);

      final finger = await _hold(tester, const Offset(100, 500), 40);
      expect(rig.gestures.started, 1);
      rig.navigator.currentState!.removeRoute(ModalRoute.of(tester.element(find.text('level')))!);
      await tester.pumpAndSettle();
      expect(rig.inLevel, isFalse, reason: 'the route is gone with the finger still down');
      expect(rig.gestures.stopped, rig.gestures.started, reason: 'every gesture the route took was given back');
      await finger.up();
      await tester.pumpAndSettle();
    });
  });

  group('a system back under a held finger', () {
    testWidgets('a release past the tick after it leaves Home where it is', (tester) async {
      _window(tester);
      final rig = _Rig();
      await tester.pumpWidget(rig.build());
      await tester.tap(find.text('home'));
      await tester.pumpAndSettle();
      expect(rig.inLevel, isTrue);

      final finger = await _hold(tester, const Offset(100, 500), 300);
      rig.navigator.currentState!.pop();
      await tester.pump();
      await finger.up();
      await tester.pumpAndSettle();
      expect(rig.inLevel, isFalse);
      expect(find.text('home'), findsOneWidget, reason: 'Home must still be there');
      expect(rig.gestures.stopped, rig.gestures.started);
    });

    testWidgets('so does a release short of the tick, which would otherwise spring back to the channel', (tester) async {
      _window(tester);
      final rig = _Rig();
      await tester.pumpWidget(rig.build());
      await tester.tap(find.text('home'));
      await tester.pumpAndSettle();

      final finger = await tester.startGesture(const Offset(100, 500));
      for (var i = 0; i < 5; i++) {
        await finger.moveBy(const Offset(8, 0));
        await tester.pump(const Duration(milliseconds: 100));
      }
      rig.navigator.currentState!.pop();
      await tester.pump();
      await finger.up();
      await tester.pumpAndSettle();
      expect(rig.inLevel, isFalse);
      expect(find.text('level', skipOffstage: false), findsNothing, reason: 'the popped route is finalized');
      expect(find.text('home'), findsOneWidget);
    });
  });
}
