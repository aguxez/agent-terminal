import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/conversation.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/nails_channel.dart';

Finder _line(String label) => find.bySemanticsLabel(label);

void main() {
  testWidgets('goals: your block, then each goal on the task grid with its state and its lead', (tester) async {
    nailsPhone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(nailsScreen(nailsState(nailsGoals)));
    await tester.pumpAndSettle();

    // Your message stays the ink block, exactly as a top-level post of yours.
    expect(find.byType(YouBlock), findsNWidgets(4));
    expect(find.textContaining('Review the deploy notes before Friday.'), findsOneWidget);

    // Each goal: `#23` in the number column, its tasks in the middle, state and lead.
    expect(_line('goal 23, 4 tasks, working, hermes 02'), findsOneWidget);
    expect(find.text('4 tasks'), findsOneWidget);
    expect(find.text('working · hermes 02'), findsOneWidget);
    expect(_line('goal 24, 2 tasks, working, hermes 01'), findsOneWidget);
    expect(_line('goal 22, 1 task, needs you, hermes 03'), findsOneWidget);
    expect(find.text('needs you · hermes 03'), findsOneWidget);
    // A finished goal's lead ended with it: the word alone, then who closed it.
    expect(_line('goal 19, 1 task, done'), findsOneWidget);
    expect(find.text('hermes 03 closed #19'), findsOneWidget);
    expect(find.text('hermes 02 started codex 01 · claude 01'), findsOneWidget);

    // A goal's tasks and every reply in its threads sit in its thread, not here.
    expect(find.text('Add reminder_at to bookings'), findsNothing);
    expect(find.textContaining('Four tasks'), findsNothing);
    expect(find.textContaining(nailsUpdate), findsNothing);
    expect(find.text('#26 '), findsNothing);
    semantics.dispose();
  });

  testWidgets("a task whose goal is older than the page draws as it did before goals, with its replies", (tester) async {
    nailsPhone(tester);
    await tester.pumpWidget(nailsScreen(nailsState([
      nailsTask('8', 1795340010, 'Rename the template', 'working', holder: nailsAgent('w17:pZ1', 'codex'), goal: '7'),
      nailsSaid('32', 1795340020, 'w17:pZ1', 'codex', '8', 'Renamed; the old name stays as an alias.'),
      ...nailsGoals,
    ])));
    await tester.pumpAndSettle();

    expect(find.text('Rename the template'), findsOneWidget, reason: 'goal 7 is not held, so its task stays');
    expect(find.textContaining('Renamed; the old name'), findsOneWidget);
    expect(find.text('Add reminder_at to bookings'), findsNothing, reason: "goal 23 is held, so its task is in its thread");
  });

  testWidgets('a goal that needs you wears the yellow square in the state column', (tester) async {
    nailsPhone(tester);
    await tester.pumpWidget(nailsScreen(nailsState(nailsGoals)));
    await tester.pumpAndSettle();
    final row = find.ancestor(of: find.text('needs you · hermes 03'), matching: find.byType(Row)).first;
    final dot = tester.widget<StatusDot>(find.descendant(of: row, matching: find.byType(StatusDot)));
    expect(dot.blocked, isTrue);
  });

  testWidgets('every goal lead carries the ink bar in the strip', (tester) async {
    nailsPhone(tester);
    await tester.pumpWidget(nailsScreen(nailsState(nailsGoals)));
    await tester.pumpAndSettle();
    for (final lead in ['w17:p38', 'w17:p3G', 'w17:p3S']) {
      expect(find.byKey(ValueKey('lead $lead')), findsAtLeastNWidgets(1), reason: lead);
    }
    expect(find.byKey(const ValueKey('lead w17:pZ1')), findsNothing);
  });

  testWidgets('a fourth goal waits: no lead, an empty middle, and the line that says why', (tester) async {
    nailsPhone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(nailsScreen(nailsState([...nailsGoals, nailsWaiting])));
    await tester.pumpAndSettle();
    await tester.fling(find.byType(CustomScrollView), const Offset(0, -20000), 8000);
    await tester.pumpAndSettle();
    expect(_line('goal 29, 0 tasks, waiting'), findsOneWidget);
    expect(find.text('waiting'), findsOneWidget);
    expect(find.text('0 tasks'), findsNothing);
    expect(find.text('#29 waits for a free lead; 3 goals run'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('closed goals: by its lead, by you (canceled), and by itself with its merge', (tester) async {
    nailsPhone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(nailsScreen(nailsState([nailsGoals.first, ...nailsDone])));
    await tester.pumpAndSettle();
    expect(find.text('hermes 03 closed #19'), findsOneWidget);
    expect(_line('goal 20, 2 tasks, canceled'), findsOneWidget);
    expect(find.text('you closed #20'), findsOneWidget);
    expect(_line('goal 21, 2 tasks, done'), findsOneWidget);
    expect(find.text('#21 closed itself'), findsOneWidget);
    expect(find.text('0d41b2e · merged into main'), findsOneWidget);
    expect(find.text('result'), findsOneWidget, reason: 'only the merge leaves a result line');
    semantics.dispose();
  });

  testWidgets("a goal counts the replies in its own thread since you opened it, not its tasks' (BR)", (tester) async {
    nailsPhone(tester);
    final semantics = tester.ensureSemantics();
    final goals = [
      ...nailsGoals,
      nailsSaid('32', 1795340145, 'w17:p3G', 'hermes-2', '23', nailsUpdate),
    ];
    final opened = DateTime.fromMillisecondsSinceEpoch(1795340135 * 1000);
    await tester.pumpWidget(nailsScreen(nailsState(goals), reads: {null: opened, '23': opened, '24': opened}));
    await tester.pumpAndSettle();

    // #30 and #32 are in #23's thread after you looked; #31 is in task #26's.
    expect(find.text('2 new'), findsOneWidget);
    expect(_line('goal 23, 4 tasks, working, hermes 02, 2 new replies'), findsOneWidget);
    expect(find.text('4 tasks'), findsOneWidget, reason: 'the count follows the task count');
    expect(_line('goal 24, 2 tasks, working, hermes 01'), findsOneWidget, reason: 'no news, no count');

    await tester.tap(_line('goal 23, 4 tasks, working, hermes 02, 2 new replies'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('Back to the channel'));
    await tester.pumpAndSettle();
    expect(find.text('2 new'), findsNothing, reason: 'opening the goal clears it');
    expect(_line('goal 23, 4 tasks, working, hermes 02'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('a failed goal: red failed, the board\'s reason, and who gave up on it (BR)', (tester) async {
    nailsPhone(tester);
    final semantics = tester.ensureSemantics();
    final failed = nailsGoal('30', 1795340500, 'Move reminders to SMS for clients without email.', 'failed',
        tasks: 1,
        closed: '{"by":"lead","name":"hermes 03"}',
        result: 'no SMS provider is configured for this workspace');
    await tester.pumpWidget(nailsScreen(nailsState([failed])));
    await tester.pumpAndSettle();

    expect(_line('goal 30, 1 task, failed'), findsOneWidget);
    expect(find.text('failed'), findsOneWidget);
    expect(find.text('hermes 03 gave up on #30'), findsOneWidget);
    expect(find.text('hermes 03 closed #30'), findsNothing);
    expect(find.text('reason'), findsOneWidget);
    expect(find.text('result'), findsNothing);
    expect(find.text('no SMS provider is configured for this workspace'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets("a goal whose lead never started reads failed with the host's reason and no closer (BR)", (tester) async {
    nailsPhone(tester);
    final semantics = tester.ensureSemantics();
    final unstarted = nailsGoal('31', 1795340800, "Add the booking's address to the reminder.", 'failed',
        result: "its lead didn't start · hermes exited before its first prompt");
    await tester.pumpWidget(nailsScreen(nailsState([unstarted])));
    await tester.pumpAndSettle();

    expect(_line('goal 31, 0 tasks, failed'), findsOneWidget);
    expect(find.text('reason'), findsOneWidget);
    expect(find.text("its lead didn't start · hermes exited before its first prompt"), findsOneWidget);
    expect(find.textContaining('gave up'), findsNothing);
    expect(find.textContaining('closed'), findsNothing);
    semantics.dispose();
  });

  testWidgets("a goal's thread: its head, its lead's run, its tasks in the drop, and the box writes into it",
      (tester) async {
    nailsPhone(tester);
    final semantics = tester.ensureSemantics();
    final posted = <String?>[];
    await tester.pumpWidget(nailsScreen(
      nailsState(nailsGoals),
      onPost: (text, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) {
        posted.add(thread);
        return true;
      },
    ));
    await tester.pumpAndSettle();

    await tester.tap(_line('goal 23, 4 tasks, working, hermes 02'));
    await tester.pumpAndSettle();
    expect(find.text('nails › #23'), findsOneWidget);
    // Decision CC: the head rests folded to one line in zen's title type; tap unfolds detail, state and lead.
    final title = tester.widget<Text>(find.text('Reminder email before each booking'));
    expect(title.style?.fontSize, 22);
    expect(title.maxLines, 1);
    expect(find.text('Add a reminder email 24 hours before each booking starts.'), findsNothing);
    expect(find.text('working · hermes 02'), findsNothing);
    await tester.tap(find.text('Reminder email before each booking'));
    await tester.pumpAndSettle();
    expect(find.text('Add a reminder email 24 hours before each booking starts.'), findsOneWidget);
    expect(find.text('working · hermes 02'), findsOneWidget);
    await tester.tap(find.text('Reminder email before each booking'));
    await tester.pumpAndSettle();
    expect(find.text('Add a reminder email 24 hours before each booking starts.'), findsNothing);

    // Its lead's run with no `#`, no task lines, a task's reply with its number.
    expect(find.textContaining('Four tasks'), findsOneWidget);
    expect(find.text('#23 '), findsNothing);
    expect(find.text('Add reminder_at to bookings'), findsNothing, reason: 'the goal draws no task lines (72)');
    expect(find.text('Send the reminder 24 h before'), findsNothing);
    expect(find.text('Review'), findsNothing);
    expect(find.textContaining(nailsUpdate), findsOneWidget);
    expect(find.text('#26 '), findsOneWidget);
    // Nothing of the channel's other goals.
    expect(find.textContaining('Backfill reminder_at'), findsNothing);

    await tester.enterText(find.byType(TextField), "Don't touch the booking service.");
    await tester.pump();
    await tester.tap(find.widgetWithText(AtButton, '↵'));
    await tester.pumpAndSettle();
    expect(posted, ['23'], reason: 'a reply in the goal, never another goal');

    // A task opens its own thread from the strip's drop, and Back returns to the goal's.
    await tester.tap(find.text('4 tasks'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Send the reminder 24 h before'));
    await tester.pumpAndSettle();
    expect(find.text('nails › #26'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Back to the channel'));
    await tester.pumpAndSettle();
    expect(find.text('nails › #23'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Back to the channel'));
    await tester.pumpAndSettle();
    expect(find.text('nails › channel'), findsOneWidget);
    semantics.dispose();
  });

  test("a post is landed by the goal that carries its id", () {
    var state = nailsState(nailsGoals);
    state = postSent(
      state,
      PendingPost(request: 7, channel: 'nails', text: 'Send a digest every Monday.'),
    );
    state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject('{"type":"posted","request":7,"id":"29"}'))));
    expect(state.posts.keys, [7], reason: 'posted, not on the board yet');
    final from = state.channelById('nails')!.entries.length;
    state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(
        '{"type":"channel","channel":"nails","from":$from,"entries":[$nailsWaiting]}'))));
    expect(state.posts, isEmpty);
  });

  group('closing a goal is tracked until the host answers', () {
    AppState sent() => closeGoalSent(nailsState(nailsGoals), const GoalClose(request: 4, channel: 'nails', goal: '23'));

    test('sent', () {
      expect(sent().closes.keys, ['23']);
      expect(sent().closes['23']?.failure, isNull);
    });

    test('closed: it leaves', () {
      final state = reduce(sent(), ServerEvent(ServerMsg.fromJson(jsonObject('{"type":"goal_closed","request":4}'))));
      expect(state.closes, isEmpty);
    });

    test('failed: it keeps why', () {
      final state = reduce(sent(), ServerEvent(ServerMsg.fromJson(jsonObject(
          '{"type":"close_goal_failed","request":4,"reason":"no goal 23"}'))));
      expect(state.closes['23']?.failure, 'no goal 23');
    });

    test("another request's answer changes nothing", () {
      final state = reduce(sent(), ServerEvent(ServerMsg.fromJson(jsonObject('{"type":"goal_closed","request":5}'))));
      expect(state.closes.keys, ['23']);
    });

    test('a dropped link says it did not land, as Close workspace does', () {
      final state = reduce(sent(), const ConnectionEvent(Connection.reconnecting));
      expect(state.closes['23']?.failure, 'the connection dropped');
    });
  });
}
