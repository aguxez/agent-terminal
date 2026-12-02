import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/screens/goal_row.dart';
import 'package:agent_terminal/screens/home_row.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/frame.dart';
import 'support/screen_helpers.dart';

const _asks = (goal: '23', words: 'Can I apply the pending migrations on staging?');

void main() {
  test("a goal's line says what the design says", () {
    const goal = GoalRowData(id: '23', title: 'Reminders', state: GoalRowState.working, lead: 'hermes-7', done: 1, tasks: 4);
    expect(goalRowLine(goal), '1 of 4 tasks done · hermes-7');
    expect(
      goalRowLine(const GoalRowData(id: '32', title: 't', state: GoalRowState.working, lead: 'hermes-10')),
      'starting · hermes-10',
    );
    expect(
      goalRowLine(const GoalRowData(
        id: '23',
        title: 't',
        state: GoalRowState.needsYou,
        lead: 'hermes-7',
        question: (agent: 'codex-2', words: 'Can I apply them?'),
      )),
      'codex-2 asks · Can I apply them?',
    );
    expect(
      goalRowLine(const GoalRowData(id: '19', title: 't', state: GoalRowState.finished, result: 'merged into main · 0d41b2e')),
      'merged into main · 0d41b2e',
    );
    expect(goalRowLine(const GoalRowData(id: '19', title: 't', state: GoalRowState.finished)), 'done');
    expect(
      goalRowLine(const GoalRowData(id: '8', title: 't', state: GoalRowState.failed, note: "its lead didn't start")),
      "its lead didn't start",
    );
  });

  testWidgets('a goal row opens its goal and dims once finished', (tester) async {
    final handle = tester.ensureSemantics();
    var taps = 0;
    await tester.pumpWidget(frame(GoalRow(
      goal: const GoalRowData(id: '19', title: 'Fix the timezone bug', state: GoalRowState.finished, unread: 2),
      onTap: () => taps++,
    )));
    expect(find.text('#19'), findsOneWidget);
    expect(find.text('2 new'), findsOneWidget);
    expect(tester.widget<Text>(find.text('Fix the timezone bug')).style?.color, AtColors.mu);
    expect(find.bySemanticsLabel('goal 19, Fix the timezone bug, finished, done, 2 new'), findsOneWidget);
    await tester.tap(find.byType(GoalRow));
    expect(taps, 1);
    handle.dispose();
  });

  test("a workspace's line", () {
    expect(homeRowLine(const HomeRowData(name: 'nails', agents: 4, questions: 2, oldest: _asks)),
        '#23 · Can I apply the pending migrations on staging?');
    expect(homeRowLine(const HomeRowData(name: 'redil', agents: 2, working: 2)), '2 goals working');
    expect(homeRowLine(const HomeRowData(name: 'redil', agents: 2, working: 1)), '1 goal working');
    expect(homeRowLine(const HomeRowData(name: 'datfit', agents: 1)), 'resting');
    expect(homeRowLine(const HomeRowData(name: 'datfit', agents: 1, questions: 1)), 'needs you');
    expect(homeRowLine(const HomeRowData(name: 'tree', agents: 1, silent: true)), isNull);
  });

  testWidgets('a quiet row counts its agents', (tester) async {
    phone(tester);
    await tester.pumpWidget(frame(HomeRow(
      row: const HomeRowData(name: 'datfit', agents: 1),
      onOpen: () {},
      onHold: () {},
      onAnswerOldest: () {},
    )));
    expect(find.text('1 agent'), findsOneWidget);
    expect(find.byKey(const ValueKey('waiting')), findsNothing);
    expect(tester.widget<Text>(find.text('datfit')).style?.color, AtColors.mu);
  });

  testWidgets('the yellow square is the only other tap, and opens the oldest', (tester) async {
    phone(tester);
    final handle = tester.ensureSemantics();
    final did = <String>[];
    await tester.pumpWidget(frame(HomeRow(
      row: const HomeRowData(name: 'nails', agents: 4, questions: 2, oldest: _asks),
      onOpen: () => did.add('open'),
      onHold: () => did.add('hold'),
      onAnswerOldest: () => did.add('oldest'),
    )));
    expect(find.text('4 agents'), findsNothing);
    expect(find.text('+1'), findsOneWidget);
    expect(find.text('2'), findsOneWidget);
    expect(find.bySemanticsLabel('nails, needs you: goal 23. Open workspace'), findsOneWidget);
    expect(find.bySemanticsLabel('2 questions wait for you. Answer the oldest'), findsOneWidget);
    expect(tester.getSize(find.byKey(const ValueKey('waiting'))), const Size.square(AtSizes.hit));
    await tester.tap(find.byKey(const ValueKey('waiting')));
    await tester.tap(find.text('nails'));
    await tester.tapAt(tester.getTopLeft(find.byType(HomeRow)) + const Offset(2, 2));
    expect(did, ['oldest', 'open', 'open']);

    did.clear();
    for (final at in [find.text('nails'), find.byKey(const ValueKey('waiting'))]) {
      await tester.longPress(at);
    }
    expect(did, ['hold'], reason: 'holding the row is its menu; holding the square is nothing');
    handle.dispose();
  });

  testWidgets('as last seen, nothing claims to wait', (tester) async {
    phone(tester);
    await tester.pumpWidget(frame(HomeRow(
      row: const HomeRowData(name: 'nails', agents: 4, questions: 2, oldest: _asks, stale: true),
      onOpen: () {},
      onHold: () {},
      onAnswerOldest: () {},
    )));
    expect(find.byKey(const ValueKey('waiting')), findsNothing);
    expect(find.text('4 agents'), findsOneWidget);
    expect(find.textContaining('#23'), findsNothing, reason: 'no line while nothing can be claimed');
  });
}
