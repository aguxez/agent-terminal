import 'package:agent_terminal/design/motion.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/agent_peek_of.dart';
import 'package:agent_terminal/screens/connection_line.dart';
import 'package:agent_terminal/screens/goal_row.dart';
import 'package:agent_terminal/screens/level_route.dart';
import 'package:agent_terminal/screens/question_block.dart';
import 'package:agent_terminal/screens/strip_tile.dart';
import 'package:agent_terminal/screens/workspace_view.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/goal_terms.dart';
import 'package:agent_terminal/state/term_dials.dart';
import 'package:agent_terminal/state/workspace_goals.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/screen_helpers.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _hermes = '{"kind":"agent","pane":"w17:p1","profile":"hermes"}';
const _codex = '{"kind":"agent","pane":"w17:p2","profile":"codex"}';

String _agent(String id, int tab, String harness, String status, [String member = '']) =>
    '{"id":"$id","tab":$tab,"kind":{"kind":"agent","harness":{"name":"$harness"},"status":"$status",'
    '"completion_seq":1,"state_change_seq":1},"title":"Send the reminder","size":{"cols":120,"rows":40},'
    '"seen":false${member.isEmpty ? '' : ',"member":$member'}}';

const _shell = '{"id":"w17:p4","tab":4,"kind":{"kind":"shell"},"title":"","size":{"cols":120,"rows":40},"seen":true}';

const _summary = '{"id":"23","title":"Reminder email before each booking","state":"working","lead":$_hermes,'
    '"done":1,"tasks":4,"questions":[{"task":"6","by":$_codex,"text":"Can I commit the migration?","at":1795340100}]},'
    '{"id":"24","title":"Fix the footer","state":"working","lead":$_hermes,"done":0,"tasks":0}';

String _fleet({bool led = true, bool board = true, String goals = _summary}) {
  final panes = [
    _agent('w17:p1', 1, 'hermes', 'working', led ? '{"lead":true}' : ''),
    _agent('w17:p2', 2, 'codex', led ? 'blocked' : 'idle', led ? '{"worker_of":"w17:p1","hold":"6"}' : ''),
    _agent('w17:p3', 3, 'claude', 'working'),
    _shell,
  ].join(',');
  final channel = board ? ',"channel":{"id":"nails","on_hold":1,"in_play":2,"goals":[${led ? goals : ''}]}' : '';
  return '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
      '"linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[$panes]$channel}]}';
}

String _goal(String id, String text, {String state = 'working', String more = ''}) =>
    '{"kind":"goal","id":"$id","by":{"kind":"you"},"at":17953400$id,"text":"$text","state":"$state",'
    '"tasks":${id == '23' ? 4 : 0},"lead":$_hermes$more}';

String _task6({bool answered = false}) =>
    '{"kind":"task","id":"6","goal":"23","by":$_hermes,"at":1795340050,"title":"Add reminder_at","state":"blocked",'
    '"holder":$_codex,"hold":{"by":$_codex,"text":"Can I commit the migration?","at":1795340100'
    '${answered ? ',"answered":true' : ''}}}';

String _log({bool answered = false, List<String> more = const []}) {
  final entries = [
    _goal('20', 'Move the cron job', state: 'done', more: ',"result":"merged into main","finished_at":1795340010'),
    _goal('23', 'Reminder email before each booking'),
    _task6(answered: answered),
    _goal('24', 'Fix the footer'),
    ...more,
  ].join(',');
  return '{"type":"channel","channel":"nails","from":0,"entries":[$entries]}';
}

ServerEvent _event(String line) => ServerEvent(ServerMsg.fromJson(jsonObject(line)));

AppState _state({
  bool led = true,
  bool board = true,
  String goals = _summary,
  String? log,
  bool logged = true,
  Connection connection = Connection.live,
}) {
  var state = reduce(const AppState(), _event(_welcome));
  state = reduce(state, _event(_fleet(led: led, board: board, goals: goals)));
  if (board && logged) {
    state = reduce(state, _event(log ?? (led ? _log() : '{"type":"channel","channel":"nails","from":0,"entries":[]}')));
  }
  return reduce(state, ConnectionEvent(connection));
}

typedef _Sent = ({String channel, String text, GoalTerms? terms});

final class _Calls {
  final back = <bool>[];
  final goals = <String>[];
  final agents = <String>[];
  final watched = <String>[];
  final unwatched = <String>[];
  final sent = <_Sent>[];
  final retried = <int>[];
  final terms = <TermsChoice>[];
  final older = <String>[];
  final olderRetried = <String>[];
  bool accepts = true;
}

WorkspaceScreen _view(AppState state, _Calls calls, {TermsChoice? terms, VoidCallback? onBack}) => WorkspaceScreen(
      state: state,
      workspaceId: 'w17',
      onBack: onBack ?? () => calls.back.add(true),
      onOpenGoal: calls.goals.add,
      onOpenAgent: (pane) => calls.agents.add(pane.id),
      onWatch: calls.watched.add,
      onUnwatch: calls.unwatched.add,
      onPost: (channel, text, {mentions = const [], media = const [], terms}) {
        calls.sent.add((channel: channel, text: text, terms: terms));
        return calls.accepts;
      },
      onRetryPost: (post) => calls.retried.add(post.request),
      onDeletePost: (_) {},
      onRetry: () {},
      onReadOlder: calls.older.add,
      onRetryOlder: calls.olderRetried.add,
      terms: (_) => terms,
      onTerms: (_, choice) => calls.terms.add(choice),
    );

Widget _app(Widget home) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(color: AtColors.bg, child: home),
    );

Future<_Calls> _mount(WidgetTester tester, AppState state, {TermsChoice? terms}) async {
  phone(tester);
  final calls = _Calls();
  await tester.pumpWidget(_app(_view(state, calls, terms: terms)));
  await tester.pump();
  return calls;
}

List<String> _ids(Iterable<WorkspaceGoal> goals) => [for (final goal in goals) goal.id];

Finder get _send => find.bySemanticsLabel('Send the goal');

bool _sendEnabled(WidgetTester tester) =>
    tester.getSemantics(_send).getSemanticsData().flagsCollection.isEnabled.toBoolOrNull() ?? false;

void main() {
  group('what a workspace shows (decisions CH, CN)', () {
    test('goals group by what they ask of you, finished last', () {
      final model = workspaceModel(_state(), 'w17');

      expect(_ids(model.needsYou), ['23']);
      expect(_ids(model.working), ['24']);
      expect(_ids(model.finished), ['20']);
      expect(goalRowLine(model.needsYou.single.row), 'codex 01 asks · Can I commit the migration?');
      expect(goalRowLine(model.working.single.row), 'starting · hermes 01');
      expect(goalRowLine(model.finished.single.row), 'merged into main');
      expect(model.leads, {'w17:p1': '23'});
      expect(model.agents.first.id, 'w17:p2', reason: 'needs you first');
      expect(model.shells, 1);
    });

    test("the fleet's summary lists the open goals before the log comes", () {
      final model = workspaceModel(_state(logged: false), 'w17');

      expect(_ids(model.needsYou), ['23']);
      expect(_ids(model.working), ['24']);
      expect(goalRowLine(model.needsYou.single.row), 'codex 01 asks · Can I commit the migration?');
      expect(model.loading, isFalse);
    });

    test('a question the log shows answered is gone though the summary still lists it', () {
      final model = workspaceModel(_state(log: _log(answered: true)), 'w17');

      expect(model.needsYou, isEmpty);
      expect(_ids(model.working), ['24', '23']);
      expect(goalRowLine(model.working.last.row), '1 of 4 tasks done · hermes 01');
    });

    test('a goal only the log holds reads its own holds', () {
      final model = workspaceModel(_state(goals: ''), 'w17');

      expect(_ids(model.needsYou), ['23']);
      expect(model.needsYou.single.questions.single.task, '6');
    });

    test('a stalled goal reads failed and stays open, a canceled one is over', () {
      final log = _log(more: [
        _goal('25', 'Stuck one', more: ',"stalled":true'),
        _goal('21', 'Dropped one', state: 'canceled', more: ',"finished_at":1795340005'),
      ]);
      final model = workspaceModel(_state(log: log), 'w17');

      final stalled = model.working.firstWhere((goal) => goal.id == '25');
      expect(stalled.row.state, GoalRowState.failed);
      expect(goalRowLine(stalled.row), 'hermes 01 stopped without finishing');
      expect(_ids(model.finished), ['20', '21']);
      expect(model.finished.last.row.state, GoalRowState.canceled);
    });

    test('with no lead and no goal it lists its agents; with nothing known yet it is loading', () {
      expect(workspaceModel(_state(led: false), 'w17').led, isFalse);
      expect(workspaceModel(_state(led: false), 'w17').loading, isFalse);
      expect(workspaceModel(_state(led: false, logged: false), 'w17').loading, isTrue);
      expect(workspaceModel(_state(board: false), 'w17').loading, isFalse);
    });

    test('replies since a goal was last open are counted', () {
      final reply = '{"kind":"message","id":"40","thread":"24","by":$_hermes,"at":1795340200,"text":"On it."}';
      final goal = workspaceModel(_state(log: _log(more: [reply])), 'w17').working.single;

      expect(goal.rowSince(1795340100).unread, 1);
      expect(goal.rowSince(1795340200).unread, 0);
      expect(goal.rowSince(null).unread, 0);
    });
  });

  group('the workspace screen', () {
    testWidgets('heads with its name and folder, then the strip and the groups', (tester) async {
      final calls = await _mount(tester, _state());

      expect(find.text('nails'), findsWidgets);
      expect(find.text('devbox › ~/workspace/nails'), findsOneWidget);
      expect(find.bySemanticsLabel('Agents in nails'), findsOneWidget);
      expect(find.text('3 agents'), findsOneWidget);
      expect(find.text('// needs you · 1'), findsOneWidget);
      expect(find.text('// working · 1'), findsOneWidget);
      expect(find.text('// finished · 1'), findsOneWidget);
      expect(find.byType(GoalRow), findsNWidgets(3));
      expect(find.textContaining('new goal for nails · a lead plans it and starts the agents', findRichText: true),
          findsOneWidget);
      expect(find.text('What do you want done?'), findsOneWidget);
      expect(calls.watched, ['nails']);

      await tester.pumpWidget(const SizedBox());
      expect(calls.unwatched, ['nails']);
    });

    testWidgets('draws as screenshots for review, led and with no lead', (tester) async {
      await _mount(tester, _state());
      await tester.pumpAndSettle();
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/workspace.png'));

      await tester.pumpWidget(const SizedBox());
      await _mount(tester, _state(led: false));
      await tester.pumpAndSettle();
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/workspace-no-lead.png'));
    });

    testWidgets('the strip puts who needs you first, and a tap asks for the peek', (tester) async {
      final calls = await _mount(tester, _state());

      final tiles = tester.widgetList<StripTile>(find.byType(StripTile)).map((tile) => tile.agent.id);
      expect(tiles.first, 'w17:p2');
      await tester.tap(find.bySemanticsLabel('hermes 01, working, leads goal 23'));
      expect(calls.agents, ['w17:p1']);
    });

    testWidgets('a goal row opens its goal', (tester) async {
      final calls = await _mount(tester, _state());

      await tester.tap(find.text('Fix the footer'));
      expect(calls.goals, ['24']);
    });

    testWidgets('with no lead it lists agents by name and says the first goal starts one', (tester) async {
      final calls = await _mount(tester, _state(led: false));

      expect(find.text('// agents · 3'), findsOneWidget);
      expect(find.byType(StripTile), findsNothing);
      expect(find.text('// 1 shell\n// no lead here yet. your first goal starts one.'), findsOneWidget);
      expect(find.textContaining('new goal for nails · starts a lead to plan it', findRichText: true), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('claude 01, tab 3, working'));
      expect(calls.agents, ['w17:p3']);
    });

    testWidgets('with no board there is no box and no lead to promise', (tester) async {
      await _mount(tester, _state(board: false, led: false));

      expect(find.text('// agents · 3'), findsOneWidget);
      expect(find.text('// 1 shell'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
    });

    testWidgets('while the log is on its way it claims nothing about a lead', (tester) async {
      await _mount(tester, _state(led: false, logged: false));

      expect(find.textContaining('no lead here yet'), findsNothing);
      expect(find.textContaining('// agents'), findsNothing);
      expect(find.byType(TextField), findsOneWidget);
    });

    testWidgets('an unavailable board says so above the box and holds the goal back', (tester) async {
      final state = reduce(_state(), _event('{"type":"channel_failed","channel":"nails","reason":"connection refused"}'));
      final calls = await _mount(tester, state);

      expect(find.textContaining('board unavailable · connection refused', findRichText: true), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'Ship it');
      await tester.pump();
      expect(_sendEnabled(tester), isFalse);

      calls.watched.clear();
      await tester.tap(find.bySemanticsLabel('Retry'));
      expect(calls.watched, ['nails']);
    });

    testWidgets('while devbox is away no tile claims a state and nothing sends', (tester) async {
      await _mount(tester, _state(connection: Connection.reconnecting));

      expect(find.byType(ConnectionLine), findsOneWidget);
      expect(find.bySemanticsLabel('codex 01, last seen'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'Ship it');
      await tester.pump();
      expect(_sendEnabled(tester), isFalse);
    });

    testWidgets('a gone workspace says so', (tester) async {
      final state = reduce(_state(), _event('{"type":"fleet","revision":4,"workspaces":[]}'));
      await _mount(tester, state);

      expect(find.text('This workspace is gone.'), findsOneWidget);
    });

    testWidgets('a long history builds only the rows near the screen (docs/PERFORMANCE.md)', (tester) async {
      final many = [
        for (var i = 100; i < 600; i++)
          '{"kind":"goal","id":"$i","by":{"kind":"you"},"at":1795340$i,"text":"Old goal $i","state":"done",'
              '"tasks":1,"finished_at":1795340$i}',
      ];
      await _mount(tester, _state(log: _log(more: many)));

      expect(find.text('// finished · 501'), findsOneWidget);
      expect(find.byType(GoalRow).evaluate().length, lessThan(30));
    });
  });

  group('older goals (decision BN)', () {
    final many = [
      for (var i = 100; i < 140; i++)
        '{"kind":"goal","id":"$i","by":{"kind":"you"},"at":1795340$i,"text":"Old goal $i","state":"done",'
            '"tasks":1,"finished_at":1795340$i}',
    ];

    testWidgets('reading toward the end of the list asks for the page before', (tester) async {
      final calls = await _mount(tester, _state(log: _log(more: many)));
      await tester.pumpAndSettle();
      expect(calls.older, isEmpty, reason: 'the list opens at its top, far from its end');

      await tester.flingFrom(const Offset(200, 500), const Offset(0, -8000), 6000);
      await tester.pumpAndSettle();
      expect(calls.older, contains('nails'), reason: 'the controller asks once per oldest message');
    });

    testWidgets('a page that did not load says so, and retry asks again', (tester) async {
      final failed = reduce(_state(), _event(
          '{"type":"channel_older_failed","channel":"nails","before":"20","reason":"the board did not answer"}'));
      final calls = await _mount(tester, failed);
      await tester.pumpAndSettle();
      expect(find.text("earlier messages didn't load · "), findsOneWidget);
      await tester.tap(find.text('retry'));
      expect(calls.olderRetried, ['nails']);
    });
  });

  group('sending a goal (decision CL)', () {
    testWidgets('it goes with the terms the dials hold, which are then remembered', (tester) async {
      final calls = await _mount(tester, _state());

      expect(_sendEnabled(tester), isFalse);
      await tester.enterText(find.byType(TextField), 'Add a footer link');
      await tester.pumpAndSettle();
      expect(_sendEnabled(tester), isTrue);
      await tester.tap(_send);
      await tester.pumpAndSettle();

      final sent = calls.sent.single;
      expect(sent.channel, 'nails');
      expect(sent.text, 'Add a footer link');
      expect(sent.terms?.done, rememberedDials(null).done);
      expect(sent.terms?.access, rememberedDials(null).access);
      expect(calls.terms.single, rememberedDials(null));
      expect(tester.widget<TextField>(find.byType(TextField)).controller?.text, '');
    });

    testWidgets("the box starts on the workspace's last terms", (tester) async {
      const last = TermsChoice(done: DoneMeans.report, access: Access.full, backMinutes: null);
      final calls = await _mount(tester, _state(), terms: last);

      await tester.enterText(find.byType(TextField), 'Count the bookings');
      await tester.pumpAndSettle();
      await tester.tap(_send);
      await tester.pumpAndSettle();

      expect(calls.sent.single.terms?.done, DoneMeans.report);
      expect(calls.sent.single.terms?.access, Access.full);
    });

    testWidgets('one on its way carries the terms it was sent with, short', (tester) async {
      final terms = const TermsChoice(access: Access.full).at(DateTime(2026, 11, 26, 10, 12));
      final state = postSent(_state(), PendingPost(request: 9, channel: 'nails', text: 'Add a footer link', terms: terms));
      await _mount(tester, state);
      expect(find.text(termsCaption(terms)), findsOneWidget);
    });

    testWidgets('one that never left keeps its words and says so', (tester) async {
      final calls = await _mount(tester, _state());
      calls.accepts = false;

      await tester.enterText(find.byType(TextField), 'Keep me');
      await tester.pumpAndSettle();
      await tester.tap(_send);
      await tester.pumpAndSettle();

      expect(find.text('// not sent · text kept'), findsOneWidget);
      expect(find.text('Keep me'), findsOneWidget);
      expect(calls.terms, isEmpty);
    });

    testWidgets('one on its way reads as sent, and a failed one sends again on a tap', (tester) async {
      final failed = const PendingPost(request: 41, channel: 'nails', text: 'Ship it.').failed('no link');
      final calls = await _mount(tester, _state().copyWith(mutations: Mutations.empty.add(failed)));

      expect(find.text('you · not sent · no link · tap to resend'), findsOneWidget);
      await tester.tap(find.text('Ship it.'));
      expect(calls.retried, [41]);
    });

    testWidgets('a goal that lands lights its row once', (tester) async {
      phone(tester);
      final calls = _Calls();
      const post = PendingPost(request: 41, channel: 'nails', text: 'Ship it.');
      final base = _state();
      await tester.pumpWidget(_app(_view(base.copyWith(mutations: Mutations.empty.add(post.posted('30'))), calls)));
      await tester.pump();
      final landed = reduce(
        base,
        _event('{"type":"channel","channel":"nails","from":4,"entries":[${_goal('30', 'Ship it.')}]}'),
      );
      await tester.pumpWidget(_app(_view(landed, calls)));
      await tester.pump();

      final row = find.widgetWithText(GoalRow, 'Ship it.');
      expect(tester.widget<GoalRow>(row).lit, isTrue);
      expect(find.descendant(of: row, matching: find.byType(LightOnce)), findsOneWidget);
      await tester.pump(aeLight);
    });
  });

  group('the peek of an agent here (decision CJ)', () {
    test('a lead shows the goal it leads, a worker the goal and task it holds', () {
      final state = _state();
      final workspace = state.workspaceById('w17')!;
      final model = workspaceModel(state, 'w17');

      final lead = peekAgent(state, workspace, model, state.paneById('w17:p1')!);
      expect(lead.tile.leads, '23');
      expect(lead.goal?.id, '23');
      expect(lead.goal?.task, isNull);

      final worker = peekAgent(state, workspace, model, state.paneById('w17:p2')!);
      expect(worker.tile.leads, isNull);
      expect(worker.goal?.id, '23');
      expect(worker.goal?.task?.id, '6');
      expect(worker.doing, 'Can I commit the migration?');
    });

    test("an agent's own prompt is the peek's question", () {
      final state = reduce(
        _state(),
        _event('{"type":"asked","pane":"w17:p2","episode":1,"text":"Run this command?",'
            '"kind":{"kind":"approve","command":"git push"}}'),
      );
      final workspace = state.workspaceById('w17')!;
      final peek = peekAgent(state, workspace, workspaceModel(state, 'w17'), state.paneById('w17:p2')!);

      expect(peek.question?.ask, isA<PaneAsk>());
    });
  });

  group('the Levels motion (decision CH)', () {
    Future<_Calls> push(WidgetTester tester, {bool instant = false}) async {
      phone(tester);
      final calls = _Calls();
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(MaterialApp(
        navigatorKey: navigator,
        theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
        home: const LevelUnder(child: Material(child: Text('home below'))),
      ));
      navigator.currentState!.push(LevelRoute(
        still: false,
        instant: instant,
        page: (context) => Material(child: _view(_state(), calls, onBack: () => navigator.currentState!.maybePop())),
      ));
      await tester.pumpAndSettle();
      return calls;
    }

    final view = find.byType(WorkspaceScreen);

    testWidgets('comes in from 16px right', (tester) async {
      phone(tester);
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(MaterialApp(navigatorKey: navigator, home: const Material(child: Text('home below'))));
      navigator.currentState!.push(LevelRoute(still: false, page: (_) => const Material(child: Text('level'))));
      await tester.pump();
      await tester.pump();

      expect(tester.getTopLeft(find.text('level')).dx, closeTo(16, 0.5));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text('level')).dx, 0);
    });

    testWidgets('follows the finger 1:1 and lands past 40% of the width', (tester) async {
      await push(tester);
      final finger = await tester.startGesture(const Offset(40, 500));
      await finger.moveBy(const Offset(20, 0));
      await finger.moveBy(const Offset(80, 0), timeStamp: const Duration(milliseconds: 400));
      await tester.pump();
      final at = tester.getTopLeft(view).dx;
      await finger.moveBy(const Offset(50, 0), timeStamp: const Duration(milliseconds: 800));
      await tester.pump();
      expect(tester.getTopLeft(view).dx - at, closeTo(50, 0.5));
      expect(find.text('home below'), findsOneWidget, reason: 'the level underneath shows');

      await finger.moveBy(const Offset(100, 0), timeStamp: const Duration(milliseconds: 1600));
      await finger.up(timeStamp: const Duration(milliseconds: 2400));
      await tester.pumpAndSettle();
      expect(view, findsNothing);
    });

    testWidgets('a short slow swipe goes back to rest', (tester) async {
      await push(tester);
      await tester.timedDragFrom(const Offset(40, 500), const Offset(90, 0), const Duration(seconds: 1));
      await tester.pumpAndSettle();

      expect(view, findsOneWidget);
      expect(tester.getTopLeft(view).dx, 0);
    });

    testWidgets('a short flick lands', (tester) async {
      await push(tester);
      await tester.flingFrom(const Offset(40, 500), const Offset(90, 0), 1500);
      await tester.pumpAndSettle();

      expect(view, findsNothing);
    });

    testWidgets('a swipe that starts on the strip scrolls it instead', (tester) async {
      await push(tester);
      await tester.flingFrom(tester.getCenter(find.byType(StripTile).first), const Offset(200, 0), 1500);
      await tester.pumpAndSettle();

      expect(view, findsOneWidget);
    });

    testWidgets('Back brings the level underneath in from the left', (tester) async {
      await push(tester);
      await tester.tap(find.bySemanticsLabel('Back to Home'));
      await tester.pump();
      await tester.pump();

      expect(view, findsNothing);
      expect(tester.getTopLeft(find.text('home below')).dx, lessThan(0));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text('home below')).dx, 0);
    });

    testWidgets('Escape leaves at once, with nothing to wait for', (tester) async {
      await push(tester, instant: true);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.pump();

      expect(view, findsNothing);
      expect(tester.getTopLeft(find.text('home below')).dx, 0);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.escape);
    });
  });
}
