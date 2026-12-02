import 'package:agent_terminal/design/pane.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/screens/page_turn.dart';
import 'package:agent_terminal/screens/surface.dart';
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

/// Home and a channel as the app builds them, with the channel holding one
/// wide code block, so a swipe's every rule runs on the real route.
class _Rig {
  _Rig({this.still = false});

  final bool still;
  final navigator = GlobalKey<NavigatorState>();
  final gestures = _Gestures();
  var begun = 0;
  var gone = 0;
  var rowTaps = 0;

  Widget build() => MaterialApp(
    navigatorKey: navigator,
    navigatorObservers: [gestures],
    home: SurfaceBeside(
      child: Material(
        color: AtColors.bg,
        child: SurfaceZone(
          dir: -1,
          begin: () {
            begun++;
            return SurfacePeek.enter(navigator.currentState!, _route(), onGone: () => gone++);
          },
          child: const Center(child: Text('home')),
        ),
      ),
    ),
  );

  SurfaceRoute _route() {
    final size = MediaQuery.sizeOf(navigator.currentContext!);
    final docked = size.width >= 840 && size.height >= 600;
    return SurfaceRoute(
      docked: docked,
      width: docked ? 480 : size.width,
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
              const Text('channel'),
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
  }

  bool get inChannel => navigator.currentState?.canPop() ?? false;
}

void _window(WidgetTester tester, {Size size = const Size(412, 800)}) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// Where the channel's left edge is, and where Home sits against its place.
double _channelX(WidgetTester tester) => tester.getTopLeft(find.text('channel')).dx;
double _homeX(WidgetTester tester) =>
    tester.getCenter(find.text('home', skipOffstage: false)).dx - tester.view.physicalSize.width / 2;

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

  group('Home to a channel', () {
    testWidgets('the channel follows the finger 1:1 and so does Home', (tester) async {
      _window(tester);
      final rig = _Rig();
      await tester.pumpWidget(rig.build());
      final finger = await _hold(tester, const Offset(300, 400), -150);

      expect(_channelX(tester), closeTo(412 - 150, 1));
      expect(_homeX(tester), closeTo(-150, 1), reason: 'the surface is one: both move');
      await finger.cancel();
      await tester.pumpAndSettle();
    });

    testWidgets('past the tick it lands, with one haptic tick', (tester) async {
      _window(tester);
      final ticks = <Object?>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'HapticFeedback.vibrate') ticks.add(call.arguments);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      final rig = _Rig();
      await tester.pumpWidget(rig.build());

      final finger = await _hold(tester, const Offset(380, 400), -200);
      expect(ticks, ['HapticFeedbackType.selectionClick'], reason: 'once, as it crossed 40%');
      await finger.up();
      await tester.pumpAndSettle();

      expect(rig.inChannel, isTrue);
      expect(_channelX(tester), 0);
      expect(_homeX(tester), -412, reason: 'Home waits a screen to the left, under it');
      expect(ticks, hasLength(1));
    });

    testWidgets('a short swipe springs back and takes the channel away again', (tester) async {
      _window(tester);
      final rig = _Rig();
      await tester.pumpWidget(rig.build());

      final finger = await _hold(tester, const Offset(300, 400), -100);
      expect(_channelX(tester), closeTo(312, 1));
      await finger.up();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 40));
      expect(_channelX(tester), greaterThan(312), reason: 'on its way back');
      expect(find.text('channel'), findsOneWidget, reason: 'still there, so a finger can catch it');
      await tester.pumpAndSettle();

      expect(rig.inChannel, isFalse);
      expect(rig.gone, 1, reason: 'the app is told it never landed');
      expect(find.text('channel'), findsNothing);
      expect(_homeX(tester), 0);
    });

    testWidgets('a flick lands it at any distance', (tester) async {
      _window(tester);
      final rig = _Rig();
      await tester.pumpWidget(rig.build());

      await tester.fling(find.text('home'), const Offset(-60, 0), 1200);
      await tester.pumpAndSettle();
      expect(rig.inChannel, isTrue);
      expect(_channelX(tester), 0);
    });

    testWidgets('a vertical touch, or one to the right, starts nothing', (tester) async {
      _window(tester);
      final rig = _Rig();
      await tester.pumpWidget(rig.build());

      await tester.drag(find.text('home'), const Offset(0, -120));
      await tester.drag(find.text('home'), const Offset(120, 0));
      await tester.pumpAndSettle();
      expect(rig.begun, 0);
      expect(rig.inChannel, isFalse);
    });

    testWidgets('a finger that swipes it back takes it in flight where it is', (tester) async {
      _window(tester);
      final rig = _Rig();
      await tester.pumpWidget(rig.build());
      final first = await _hold(tester, const Offset(300, 400), -100);
      await first.up();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 30));

      final at = _channelX(tester);
      expect(at, greaterThan(312));
      final caught = await tester.startGesture(Offset(at + 40, 400));
      await tester.pump(const Duration(milliseconds: 16));
      expect(_channelX(tester), greaterThan(at), reason: 'a touch that has not moved yet leaves it going');
      for (var i = 0; i < 6; i++) {
        await caught.moveBy(const Offset(10, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      final held = _channelX(tester);
      await tester.pump(const Duration(milliseconds: 200));
      expect(_channelX(tester), closeTo(held, 0.5), reason: 'the finger holds it where it is');

      await caught.moveBy(const Offset(-40, 0));
      await tester.pump(const Duration(milliseconds: 16));
      expect(_channelX(tester), closeTo(held - 40, 1.5), reason: 'and carries it 1:1, either way');
      await caught.up();
      await tester.pumpAndSettle();
    });

    testWidgets('a tap while it slides in lands it and is the row\'s tap, not a swipe back', (tester) async {
      _window(tester);
      final rig = _Rig();
      await tester.pumpWidget(rig.build());
      await tester.fling(find.text('home'), const Offset(-60, 0), 1200);
      await tester.pump(const Duration(milliseconds: 16));
      expect(_channelX(tester), inExclusiveRange(412 * 0.4, 412), reason: 'in the first 60% of the slide-in');

      await tester.tapAt(tester.getTopLeft(find.byKey(const ValueKey('row'))) + const Offset(12, 12));
      await tester.pumpAndSettle();
      expect(rig.rowTaps, 1, reason: 'the tap reached the row');
      expect(rig.inChannel, isTrue, reason: 'and did not send the channel back to Home');
      expect(_channelX(tester), 0);
    });

    testWidgets('reduced motion: it follows the finger and lands at once', (tester) async {
      _window(tester);
      final rig = _Rig(still: true);
      await tester.pumpWidget(rig.build());

      final finger = await _hold(tester, const Offset(380, 400), -200);
      expect(_channelX(tester), closeTo(212, 1), reason: 'the drag still tracks');
      await finger.up();
      await tester.pump();
      expect(_channelX(tester), 0, reason: 'landed in the next frame');
    });
  });

  group('a channel back to Home', () {
    Future<_Rig> inChannel(WidgetTester tester, {bool still = false}) async {
      _window(tester);
      final rig = _Rig(still: still);
      await tester.pumpWidget(rig.build());
      await tester.fling(find.text('home'), const Offset(-200, 0), 1200);
      await tester.pumpAndSettle();
      expect(rig.inChannel, isTrue);
      return rig;
    }

    testWidgets('from anywhere in the log, not only the edge: past the tick it returns', (tester) async {
      final rig = await inChannel(tester);
      final finger = await _hold(tester, const Offset(200, 500), 200);
      expect(_channelX(tester), closeTo(200, 1));
      expect(_homeX(tester), closeTo(-212, 1), reason: 'Home comes in from the left, abutting');
      await finger.up();
      await tester.pumpAndSettle();
      expect(rig.inChannel, isFalse);
      expect(_homeX(tester), 0);
    });

    testWidgets('a short swipe springs back to the channel', (tester) async {
      final rig = await inChannel(tester);
      final finger = await _hold(tester, const Offset(100, 500), 90);
      await finger.up();
      await tester.pumpAndSettle();
      expect(rig.inChannel, isTrue);
      expect(_channelX(tester), 0);
    });

    testWidgets('a flick right returns', (tester) async {
      final rig = await inChannel(tester);
      await tester.fling(find.text('channel'), const Offset(60, 0), 1500, warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(rig.inChannel, isFalse);
    });

    testWidgets('a swipe left in a channel does nothing', (tester) async {
      final rig = await inChannel(tester);
      await tester.dragFrom(const Offset(300, 500), const Offset(-200, 0));
      await tester.pumpAndSettle();
      expect(rig.inChannel, isTrue);
      expect(_channelX(tester), 0);
    });

    testWidgets('a code block that can still scroll back keeps the swipe, then gives it up', (tester) async {
      final rig = await inChannel(tester);
      final code = find.byKey(const ValueKey('code'));

      await tester.drag(code, const Offset(-300, 0));
      await tester.pumpAndSettle();
      expect(rig.inChannel, isTrue);

      await tester.drag(code, const Offset(100, 0));
      await tester.pumpAndSettle();
      expect(rig.inChannel, isTrue, reason: 'it scrolled back 100 of its 300 instead');
      expect(_channelX(tester), 0);

      await tester.drag(code, const Offset(300, 0));
      await tester.pumpAndSettle();
      expect(rig.inChannel, isTrue, reason: 'this one scrolled it home');

      await tester.fling(code, const Offset(120, 0), 1500);
      await tester.pumpAndSettle();
      expect(rig.inChannel, isFalse, reason: 'at its start the swipe is the surface\'s');
    });

    testWidgets('reduced motion: it lands at once', (tester) async {
      final rig = await inChannel(tester, still: true);
      final finger = await _hold(tester, const Offset(100, 500), 220);
      await finger.up();
      await tester.pump();
      expect(rig.inChannel, isFalse);
    });
  });

  group('a finger held on the route', () {
    testWidgets('a system back that removes it hands the navigator its gesture back', (tester) async {
      _window(tester);
      final rig = _Rig();
      await tester.pumpWidget(rig.build());
      await tester.fling(find.text('home'), const Offset(-200, 0), 1200);
      await tester.pumpAndSettle();
      expect(rig.inChannel, isTrue);

      final finger = await _hold(tester, const Offset(100, 500), 40);
      expect(rig.gestures.started, 1);
      rig.navigator.currentState!.removeRoute(ModalRoute.of(tester.element(find.text('channel')))!);
      await tester.pumpAndSettle();
      expect(rig.inChannel, isFalse, reason: 'the route is gone with the finger still down');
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
      await tester.fling(find.text('home'), const Offset(-200, 0), 1200);
      await tester.pumpAndSettle();
      expect(rig.inChannel, isTrue);

      final finger = await _hold(tester, const Offset(100, 500), 300);
      rig.navigator.currentState!.pop();
      await tester.pump();
      await finger.up();
      await tester.pumpAndSettle();
      expect(rig.inChannel, isFalse);
      expect(find.text('home'), findsOneWidget, reason: 'Home must still be there');
      expect(rig.gestures.stopped, rig.gestures.started);
    });

    testWidgets('so does a release short of the tick, which would otherwise spring back to the channel', (tester) async {
      _window(tester);
      final rig = _Rig();
      await tester.pumpWidget(rig.build());
      await tester.fling(find.text('home'), const Offset(-200, 0), 1200);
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
      expect(rig.inChannel, isFalse);
      expect(find.text('channel', skipOffstage: false), findsNothing, reason: 'the popped route is finalized');
      expect(_homeX(tester), closeTo(0, 0.5), reason: 'Home is back in its place');
    });
  });

  group('an expanded window', () {
    testWidgets('the channel docks as the right pane and Home stays', (tester) async {
      _window(tester, size: const Size(1203, 752));
      final rig = _Rig();
      await tester.pumpWidget(rig.build());

      final finger = await _hold(tester, const Offset(1000, 400), -200);
      expect(_homeX(tester), closeTo(0, 0.5), reason: 'Home does not travel when a pane docks');
      expect(
        tester.getTopLeft(find.text('channel')).dx,
        closeTo(1203 - 200, 1),
        reason: 'the pane comes in 1:1, from its own width',
      );
      expect(atPaneDocked.value, isTrue);
      await finger.up();
      await tester.pumpAndSettle();

      expect(rig.inChannel, isTrue);
      expect(tester.getTopLeft(find.text('channel')).dx, closeTo(1203 - 480, 1));

      rig.navigator.currentState!.pop();
      await tester.pumpAndSettle();
      expect(atPaneDocked.value, isFalse);
    });

    testWidgets('a docked page whose Stack holds a Positioned.fill and a shrunk child, as a channel does, gets the window height', (tester) async {
      _window(tester, size: const Size(1203, 752));
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(MaterialApp(navigatorKey: navigator, home: const SizedBox.shrink()));
      navigator.currentState!.push(
        SurfaceRoute(
          docked: true,
          width: 480,
          still: true,
          page: (_) => Stack(
            children: [
              Positioned.fill(child: ColoredBox(key: const ValueKey('page'), color: AtColors.bg)),
              const SizedBox.shrink(),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byKey(const ValueKey('page'))), const Size(480, 752));
      expect(tester.getTopLeft(find.byKey(const ValueKey('page'))).dx, 1203 - 480);
    });
  });
}
