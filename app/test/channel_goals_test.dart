import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/channel.dart';
import 'package:agent_terminal/screens/conversation.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

String _pane(String id, int tab, String harness, String status, String member) =>
    '{"id":"$id","tab":$tab,"kind":{"kind":"agent","harness":{"name":"$harness"},"status":"$status",'
    '"completion_seq":1,"state_change_seq":1},"title":"","size":{"cols":120,"rows":40},'
    '"seen":false,"member":$member}';

/// nails as `app/channel.html?state=goals` draws it: three goals run, each
/// with its own lead (hermes 01, 02, 03), and hermes 02's two workers.
final _fleet = '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails-development","panes":['
    '${_pane('w17:p38', 1, 'hermes', 'working', '{"lead":true}')},'
    '${_pane('w17:p3G', 2, 'hermes', 'working', '{"lead":true}')},'
    '${_pane('w17:p3S', 3, 'hermes', 'blocked', '{"lead":true}')},'
    '${_pane('w17:pZ1', 4, 'codex', 'working', '{"worker_of":"w17:p3G"}')},'
    '${_pane('w17:pZ2', 5, 'claude', 'working', '{"worker_of":"w17:p3G"}')}'
    '],"channel":{"id":"nails","on_hold":1,"in_play":3}}]}';

const _you = '{"kind":"you"}';
String _agent(String pane, String profile) => '{"kind":"agent","pane":"$pane","profile":"$profile"}';

String _goal(String id, int at, String text, String state,
        {int tasks = 0, String? lead, int? waiting, String? closed, String? result}) =>
    '{"kind":"goal","id":"$id","by":$_you,"at":$at,"text":"$text","state":"$state",'
    '${lead == null ? '' : '"lead":$lead,'}"tasks":$tasks'
    '${waiting == null ? '' : ',"waiting":$waiting'}'
    '${closed == null ? '' : ',"closed":$closed'}'
    '${result == null ? '' : ',"result":"$result"'}}';

String _task(String id, int at, String title, String state, {String? holder, String goal = '23'}) =>
    '{"kind":"task","id":"$id","by":${_agent('w17:p3G', 'hermes-2')},"at":$at,"title":"$title","state":"$state"'
    '${holder == null ? '' : ',"holder":$holder'},"goal":"$goal"}';

String _said(String id, int at, String pane, String profile, String thread, String text) =>
    '{"kind":"message","id":"$id","by":${_agent(pane, profile)},"at":$at,"thread":"$thread","text":"$text"}';

const _plan = "Four tasks: the migration, the job, its tests and the review. codex 01 takes #25, claude 01 #26.";
const _update = 'Job scheduled with the existing queue; writing the template now.';

/// The goals frame, and #23's own tasks and replies, which the channel's log
/// leaves to the goal's thread.
final _goals = [
  _goal('19', 1795340000, 'Review the deploy notes before Friday.', 'done',
      tasks: 1, lead: _agent('w17:p9', 'hermes-9'), closed: '{"by":"lead","name":"hermes 03"}'),
  _goal('22', 1795340060, 'Widen the window to 48 h for bookings made late.', 'blocked',
      tasks: 1, lead: _agent('w17:p3S', 'hermes-3')),
  _goal('23', 1795340120, 'Reminder email before each booking\\nAdd a reminder email 24 hours before each booking starts.',
      'working', tasks: 4, lead: _agent('w17:p3G', 'hermes-2')),
  '{"kind":"host","at":1795340130,"did":{"kind":"started","lead":"w17:p3G","workers":["w17:pZ1","w17:pZ2"]}}',
  _said('30', 1795340140, 'w17:p3G', 'hermes-2', '23', _plan),
  _task('25', 1795340150, 'Add reminder_at to bookings', 'working', holder: _agent('w17:pZ1', 'codex')),
  _task('26', 1795340151, 'Send the reminder 24 h before', 'working', holder: _agent('w17:pZ2', 'claude')),
  _task('27', 1795340152, 'Tests for the reminder job', 'waiting'),
  _task('28', 1795340153, 'Review', 'waiting'),
  _goal('24', 1795340200, 'Backfill reminder_at on the bookings made before the migration.', 'working',
      tasks: 2, lead: _agent('w17:p38', 'hermes')),
  _said('31', 1795340300, 'w17:pZ2', 'claude', '26', _update),
];

final _waiting = _goal('29', 1795340400, "Send a digest of the week's bookings every Monday.", 'waiting', waiting: 3);

final _done = [
  _goal('20', 1795340500, 'Try the reminder at 09:00 instead of 24 h.', 'canceled',
      tasks: 2, closed: '{"by":"you"}'),
  _goal('21', 1795340600, 'Drop the old cron job once the new one is live.', 'done',
      tasks: 2, closed: '{"by":"itself","commit":"0d41b2e9c4f1aa07b2d6e3f5c8a91b4e0d2c7f13"}',
      result: 'every task of this goal is completed and in main'),
];

AppState _state(List<String> entries) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(
      '{"type":"channel","channel":"nails","from":0,"entries":[${entries.join(',')}]}'))));
  return reduce(state, const ConnectionEvent(Connection.live));
}

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget _screen(AppState state, {ChannelPost? onPost, Map<String?, DateTime> reads = const {}}) => MaterialApp(
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(
        color: AtColors.bg,
        child: ChannelScreen(
          state: state,
          workspaceId: 'w17',
          onBack: () {},
          onOpenAgent: (_) {},
          onWatch: () {},
          onUnwatch: () {},
          onPost: onPost ?? (_, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) => true,
          onResume: (_) => true,
          onRetryPost: (_) {},
          onDeletePost: (_) {},
          onRetry: () {},
          pickFiles: () async => null,
          pickMedia: (_, _) async => null,
          readAt: (thread) => reads[thread],
        ),
      ),
    );

Finder _line(String label) => find.bySemanticsLabel(label);

void main() {
  testWidgets('goals: your block, then each goal on the task grid with its state and its lead', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state(_goals)));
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
    expect(find.textContaining(_update), findsNothing);
    expect(find.text('#26 '), findsNothing);
    semantics.dispose();
  });

  testWidgets("a task whose goal is older than the page draws as it did before goals, with its replies", (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state([
      _task('8', 1795340010, 'Rename the template', 'working', holder: _agent('w17:pZ1', 'codex'), goal: '7'),
      _said('32', 1795340020, 'w17:pZ1', 'codex', '8', 'Renamed; the old name stays as an alias.'),
      ..._goals,
    ])));
    await tester.pumpAndSettle();

    expect(find.text('Rename the template'), findsOneWidget, reason: 'goal 7 is not held, so its task stays');
    expect(find.textContaining('Renamed; the old name'), findsOneWidget);
    expect(find.text('Add reminder_at to bookings'), findsNothing, reason: "goal 23 is held, so its task is in its thread");
  });

  testWidgets('a goal that needs you wears the yellow square in the state column', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_goals)));
    await tester.pumpAndSettle();
    final row = find.ancestor(of: find.text('needs you · hermes 03'), matching: find.byType(Row)).first;
    final dot = tester.widget<StatusDot>(find.descendant(of: row, matching: find.byType(StatusDot)));
    expect(dot.blocked, isTrue);
  });

  testWidgets('every goal lead carries the ink bar in the strip', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_goals)));
    await tester.pumpAndSettle();
    for (final lead in ['w17:p38', 'w17:p3G', 'w17:p3S']) {
      expect(find.byKey(ValueKey('lead $lead')), findsAtLeastNWidgets(1), reason: lead);
    }
    expect(find.byKey(const ValueKey('lead w17:pZ1')), findsNothing);
  });

  testWidgets('a fourth goal waits: no lead, an empty middle, and the line that says why', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state([..._goals, _waiting])));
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
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state([_goals.first, ..._done])));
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
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final goals = [
      ..._goals,
      _said('32', 1795340145, 'w17:p3G', 'hermes-2', '23', _update),
    ];
    final opened = DateTime.fromMillisecondsSinceEpoch(1795340135 * 1000);
    await tester.pumpWidget(_screen(_state(goals), reads: {null: opened, '23': opened, '24': opened}));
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
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final failed = _goal('30', 1795340500, 'Move reminders to SMS for clients without email.', 'failed',
        tasks: 1,
        closed: '{"by":"lead","name":"hermes 03"}',
        result: 'no SMS provider is configured for this workspace');
    await tester.pumpWidget(_screen(_state([failed])));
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
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final unstarted = _goal('31', 1795340800, "Add the booking's address to the reminder.", 'failed',
        result: "its lead didn't start · hermes exited before its first prompt");
    await tester.pumpWidget(_screen(_state([unstarted])));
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
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final posted = <String?>[];
    await tester.pumpWidget(_screen(
      _state(_goals),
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
    expect(find.textContaining(_update), findsOneWidget);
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
    var state = _state(_goals);
    state = postSent(
      state,
      PendingPost(request: 7, channel: 'nails', text: 'Send a digest every Monday.'),
    );
    state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject('{"type":"posted","request":7,"id":"29"}'))));
    expect(state.posts.keys, [7], reason: 'posted, not on the board yet');
    final from = state.channelById('nails')!.entries.length;
    state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(
        '{"type":"channel","channel":"nails","from":$from,"entries":[$_waiting]}'))));
    expect(state.posts, isEmpty);
  });

  group('closing a goal is tracked until the host answers', () {
    AppState sent() => closeGoalSent(_state(_goals), const GoalClose(request: 4, channel: 'nails', goal: '23'));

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
