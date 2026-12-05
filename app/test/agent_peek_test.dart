import 'package:redil/design/motion.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/screens/agent_peek.dart';
import 'package:redil/screens/hold_to_terminate.dart';
import 'package:redil/screens/question_block.dart';
import 'package:redil/screens/strip_tile.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/frame.dart';
import 'support/haptics.dart';
import 'support/screen_helpers.dart';

const _task = (id: '6', title: 'Run the migration on staging');

PeekAgent _agent({
  AgentStatus? status = AgentStatus.working,
  String? leads,
  PeekQuestion? question,
  String doing = 'Waiting to send one test email.',
}) =>
    PeekAgent(
      tile: TileAgent(id: 'w1:p3', name: 'codex-2', harness: 'codex', status: status, leads: leads),
      workspace: 'nails',
      tab: 3,
      goal: const PeekGoal(id: '23', title: 'Send booking reminder emails', task: _task),
      question: question,
      doing: doing,
      lastSeen: status == null ? AgentStatus.working : null,
    );

Future<List<String>> _open(WidgetTester tester, PeekAgent agent, {bool still = false}) async {
  phone(tester);
  final did = <String>[];
  late BuildContext screen;
  await tester.pumpWidget(frame(Builder(builder: (context) {
    screen = context;
    return const SizedBox.expand();
  }), still: still));
  showAgentPeek(
    context: screen,
    builder: (_) => AgentPeek(
      agent: agent,
      onOpenGoal: () => did.add('goal'),
      onOpenTerminal: () => did.add('terminal'),
      onTerminate: () => did.add('terminate'),
      onAnswer: (answer) => did.add(answer.runtimeType.toString()),
    ),
  );
  await tester.pumpAndSettle();
  return did;
}

final _peek = find.byKey(const ValueKey('agent peek'));

void main() {
  testWidgets('who it is, where its goal is, and what it is doing', (tester) async {
    final did = await _open(tester, _agent());
    expect(find.text('codex-2'), findsOneWidget);
    expect(find.text('working · nails › tab 3'), findsOneWidget);
    expect(find.text('#23 Send booking reminder emails'), findsOneWidget);
    expect(find.text('works on #6 · Run the migration on staging'), findsOneWidget);
    expect(find.text('Waiting to send one test email.'), findsOneWidget);
    await tester.tap(find.text('#23 Send booking reminder emails'));
    await tester.tap(find.text('Open terminal'));
    expect(did, ['goal', 'terminal']);
  });

  testWidgets('its question takes the place of what it is doing', (tester) async {
    final did = await _open(
      tester,
      _agent(status: AgentStatus.blocked, question: const PeekQuestion(HoldAsk('Apply the migrations?'), task: _task)),
    );
    expect(find.text('needs you · nails › tab 3'), findsOneWidget);
    expect(find.text('codex-2 asks · #6 Run the migration on staging'), findsOneWidget);
    expect(find.text('Waiting to send one test email.'), findsNothing);
    await tester.tap(find.text('Allow'));
    expect(did, ['AllowAnswer']);
  });

  testWidgets('a secret is answered by opening the terminal', (tester) async {
    const secret = Question(pane: 'w1:p3', episode: 0, text: '', kind: SecretQuestion(need: 'a token', lines: []));
    final did = await _open(tester, _agent(status: AgentStatus.blocked, question: const PeekQuestion(PaneAsk(secret))));
    await tester.tap(find.text('Type it'));
    expect(did, ['terminal']);
  });

  testWidgets('a lead has no terminate', (tester) async {
    await _open(tester, _agent(leads: '23'));
    expect(find.text('leads this goal'), findsOneWidget);
    expect(find.text('// a lead ends when its goal closes'), findsOneWidget);
    expect(find.byType(HoldToTerminate), findsNothing);
  });

  testWidgets('away from devbox it only shows what was last seen', (tester) async {
    final did = await _open(tester, _agent(status: null));
    expect(find.text('last seen · working · nails › tab 3'), findsOneWidget);
    await tester.tap(find.text('Open terminal'));
    final gesture = await tester.startGesture(tester.getCenter(find.byType(HoldToTerminate)));
    await tester.pump(tTerminate * 2);
    await gesture.up();
    expect(did, isEmpty);
  });

  testWidgets('terminating takes the whole hold', (tester) async {
    final haptics = recordHaptics(tester);
    final did = await _open(tester, _agent());
    final button = tester.getCenter(find.byType(HoldToTerminate));
    var gesture = await tester.startGesture(button);
    await tester.pump(tTerminate ~/ 2);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(did, isEmpty);
    expect(haptics, isEmpty, reason: 'an early release commits nothing');

    gesture = await tester.startGesture(button);
    await tester.pump();
    await tester.pump(tTerminate ~/ 2);
    final fill = tester.widget<ClipRect>(find.byKey(const ValueKey('terminate fill')));
    expect(fill.clipper!.getClip(const Size(100, 48)).width, closeTo(50, 5));
    await tester.pump(tTerminate ~/ 2);
    expect(did, ['terminate']);
    expect(haptics, [impact]);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(did, ['terminate']);
    expect(haptics, [impact]);
  });

  testWidgets('a finger that leaves the row lets go', (tester) async {
    final did = await _open(tester, _agent());
    final gesture = await tester.startGesture(tester.getCenter(find.byType(HoldToTerminate)));
    await tester.pump(tTerminate ~/ 2);
    await gesture.moveBy(const Offset(0, -80));
    await tester.pump(tTerminate);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(did, isEmpty);
    expect(_peek, findsOneWidget);
  });

  testWidgets('with reduced motion the hold is shorter', (tester) async {
    final did = await _open(tester, _agent(), still: true);
    final gesture = await tester.startGesture(tester.getCenter(find.byType(HoldToTerminate)));
    await tester.pump(tTerminateStill);
    expect(did, ['terminate']);
    await gesture.up();
  });

  testWidgets('a keyboard presses twice', (tester) async {
    final haptics = recordHaptics(tester);
    final did = await _open(tester, _agent());
    final focus = Focus.of(tester.element(find.descendant(of: find.byType(HoldToTerminate), matching: find.byType(Listener)).first));
    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(did, isEmpty);
    expect(haptics, isEmpty);
    expect(find.text(HoldToTerminate.armedLabel), findsWidgets);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(did, ['terminate']);
    expect(haptics, [impact]);
  });

  testWidgets('a wide window docks it, with no grab bar', (tester) async {
    phone(tester);
    tester.view.physicalSize = const Size(1280, 800);
    late BuildContext screen;
    await tester.pumpWidget(frame(Builder(builder: (context) {
      screen = context;
      return const SizedBox.expand();
    })));
    showAgentPeek(
      context: screen,
      builder: (_) => AgentPeek(
        agent: _agent(),
        onOpenGoal: () {},
        onOpenTerminal: () {},
        onTerminate: () {},
        onAnswer: (_) {},
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Open terminal'), findsOneWidget);
    expect(find.byKey(const ValueKey('grab bar')), findsNothing);
  });

  testWidgets('the grab bar drags it down, past a quarter or on a flick', (tester) async {
    await _open(tester, _agent());
    final grab = find.byKey(const ValueKey('grab bar'));
    final top = tester.getTopLeft(grab).dy;
    final height = tester.getSize(_peek).height;

    final gesture = await tester.startGesture(tester.getCenter(grab));
    await gesture.moveBy(const Offset(0, 30), timeStamp: const Duration(milliseconds: 200));
    await gesture.moveBy(const Offset(0, 10), timeStamp: const Duration(milliseconds: 600));
    await tester.pump();
    expect(tester.getTopLeft(grab).dy, greaterThan(top));
    await gesture.up(timeStamp: const Duration(milliseconds: 1200));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(grab).dy, top);

    await tester.timedDrag(grab, Offset(0, height / 3), const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(_peek, findsNothing);

    await _open(tester, _agent());
    await tester.fling(grab, const Offset(0, 60), 1500);
    await tester.pumpAndSettle();
    expect(_peek, findsNothing);
  });

  testWidgets('the grab bar ticks where letting go would dismiss, again only after backing off', (tester) async {
    final haptics = recordHaptics(tester);
    await _open(tester, _agent());
    final quarter = tester.getSize(_peek).height / 4;
    final grab = find.byKey(const ValueKey('grab bar'));
    final rest = tester.getTopLeft(grab).dy;
    final finger = await tester.startGesture(tester.getCenter(grab));
    var at = Duration.zero;
    Future<void> down(double to) async {
      at += const Duration(milliseconds: 500);
      await finger.moveBy(Offset(0, to - (tester.getTopLeft(grab).dy - rest)), timeStamp: at);
      await tester.pump();
    }

    await down(30);
    await down(quarter - 10);
    expect(haptics, isEmpty);
    await down(quarter + 10);
    expect(haptics, [tick]);
    await down(quarter + 25);
    expect(haptics, [tick]);
    await down(quarter - 15);
    await down(quarter + 15);
    expect(haptics, [tick, tick]);
    await down(quarter - 40);
    await finger.up(timeStamp: at + const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(_peek, findsOneWidget);
    expect(haptics, [tick, tick]);
  });
}
