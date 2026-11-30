import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/screens/conversation.dart';
import 'package:agent_terminal/screens/page_turn.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/nails_channel.dart';

Finder _line(String label) => find.bySemanticsLabel(label);

/// The open goal thread: its lead's plan, which only that thread draws.
Finder _inThread() => find.textContaining('Four tasks');

Future<void> _openThread(WidgetTester tester) async {
  await tester.pumpWidget(nailsScreen(nailsState(nailsGoals)));
  await tester.pumpAndSettle();
  await tester.tap(_line('goal 23, 4 tasks, working, hermes 02'));
  await tester.pumpAndSettle();
}

double _bodyLeft(WidgetTester tester) =>
    tester.getTopLeft(find.descendant(of: find.byType(PageTurn), matching: find.byType(Column)).first).dx;

double _bodyOpacity(WidgetTester tester) => tester
    .widgetList<Opacity>(find.ancestor(of: find.byType(PageTurn), matching: find.byType(Opacity)))
    .fold(1.0, (a, o) => a * o.opacity);

void main() {
  testWidgets('a thread opens with its replies 16px under the head, coming in from 16px right', (tester) async {
    nailsPhone(tester);
    await tester.pumpWidget(nailsScreen(nailsState(nailsGoals)));
    await tester.pumpAndSettle();
    await tester.tap(_line('goal 23, 4 tasks, working, hermes 02'));
    await tester.pump();
    await tester.pump(AtMotion.tFlip ~/ 2);
    expect(_bodyLeft(tester), greaterThan(0), reason: 'still on its way from the right');
    await tester.pumpAndSettle();
    expect(_bodyLeft(tester), 0);

    final log = tester.widgetList<LazyLog>(find.byType(LazyLog));
    expect(log.single.padding, const EdgeInsets.fromLTRB(20, 16, 20, 20));
  });

  testWidgets('the channel keeps its 2px under the strip and comes back in from the left', (tester) async {
    nailsPhone(tester);
    await _openThread(tester);
    await tester.tap(find.bySemanticsLabel('Back to the channel'));
    await tester.pump();
    await tester.pump(AtMotion.tFlip ~/ 2);
    expect(_bodyLeft(tester), lessThan(0));
    await tester.pumpAndSettle();
    expect(_bodyLeft(tester), 0);
    final log = tester.widgetList<LazyLog>(find.byType(LazyLog));
    expect(log.single.padding, const EdgeInsets.fromLTRB(20, 2, 20, 20));
  });

  testWidgets('the edge swipe carries head, replies and box 1:1 and fades; early release springs back', (tester) async {
    nailsPhone(tester);
    await _openThread(tester);
    final box = find.byType(TextField);
    final boxAt = tester.getTopLeft(box).dx;
    final gesture = await tester.startGesture(const Offset(6, 400));
    await gesture.moveBy(const Offset(60, 0));
    await tester.pump();
    await gesture.moveBy(const Offset(40, 0));
    await tester.pump();
    expect(_bodyLeft(tester), closeTo(100, 1));
    expect(tester.getTopLeft(box).dx - boxAt, closeTo(100, 1));
    expect(_bodyOpacity(tester), closeTo(1 - 100 / 412, 0.01));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(_bodyLeft(tester), 0);
    expect(_inThread(), findsOneWidget, reason: 'the thread stays');
  });

  testWidgets('past 40% the swipe goes back, with one tick, and the channel comes in from the left', (tester) async {
    nailsPhone(tester);
    final ticks = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'HapticFeedback.vibrate') ticks.add(call);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await _openThread(tester);
    final gesture = await tester.startGesture(const Offset(6, 400));
    await gesture.moveBy(const Offset(100, 0));
    await tester.pump();
    expect(ticks, isEmpty);
    await gesture.moveBy(const Offset(80, 0));
    await tester.pump();
    await gesture.moveBy(const Offset(20, 0));
    await tester.pump();
    expect(ticks, hasLength(1));
    await gesture.up();
    await tester.pump();
    await tester.pump(AtMotion.tFlip ~/ 2);
    expect(_inThread(), findsNothing);
    expect(_bodyLeft(tester), lessThan(0));
    await tester.pumpAndSettle();
    expect(_bodyLeft(tester), 0);
    expect(find.byType(YouBlock), findsNWidgets(4));
  });

  testWidgets('a flick faster than 0.5 px/ms goes back from a short drag', (tester) async {
    nailsPhone(tester);
    await _openThread(tester);
    await tester.flingFrom(const Offset(6, 400), const Offset(80, 0), 1200);
    await tester.pumpAndSettle();
    expect(_inThread(), findsNothing);
  });

  testWidgets('a finger catches the spring and carries on from where it is', (tester) async {
    nailsPhone(tester);
    await _openThread(tester);
    var gesture = await tester.startGesture(const Offset(6, 400));
    await gesture.moveBy(const Offset(100, 0));
    await tester.pump();
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    final caught = _bodyLeft(tester);
    expect(caught, inInclusiveRange(1, 99));
    gesture = await tester.startGesture(const Offset(6, 400));
    await gesture.moveBy(const Offset(30, 0));
    await tester.pump();
    expect(_bodyLeft(tester), closeTo(caught + 30, 3));
    await gesture.up();
    await tester.pumpAndSettle();
  });

  testWidgets('a swipe from anywhere in the log is back, but a drag from the box is not (BU)', (tester) async {
    nailsPhone(tester);
    await _openThread(tester);
    final box = tester.getCenter(find.byType(TextField));
    await tester.dragFrom(Offset(6, box.dy), const Offset(250, 0));
    await tester.pumpAndSettle();
    expect(_inThread(), findsOneWidget, reason: 'the box takes no swipe');
    expect(_bodyLeft(tester), 0);

    await tester.dragFrom(const Offset(200, 400), const Offset(250, 0));
    await tester.pumpAndSettle();
    expect(_inThread(), findsNothing, reason: 'not only the edge: the middle of the log goes back too');
  });

  testWidgets('reduced motion makes opening instant but the swipe still follows the finger', (tester) async {
    nailsPhone(tester);
    tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pumpWidget(nailsScreen(nailsState(nailsGoals)));
    await tester.pumpAndSettle();
    await tester.tap(_line('goal 23, 4 tasks, working, hermes 02'));
    await tester.pump();
    expect(_bodyLeft(tester), 0);
    final gesture = await tester.startGesture(const Offset(6, 400));
    await gesture.moveBy(const Offset(100, 0));
    await tester.pump();
    expect(_bodyLeft(tester), closeTo(100, 1));
    await gesture.up();
    await tester.pump();
    expect(_bodyLeft(tester), 0, reason: 'let go early, it is back at once');
  });
}
