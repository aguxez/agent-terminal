import 'package:redil/design/motion.dart';
import 'package:redil/design/tokens.dart';
import 'package:redil/proto/json.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/screens/menu_parts.dart';
import 'package:redil/screens/agent_peek_of.dart';
import 'package:redil/screens/connection_line.dart';
import 'package:redil/screens/pending_post.dart';
import 'package:redil/screens/canvas/canvas_desk.dart';
import 'package:redil/screens/canvas/canvas_end_bar.dart';
import 'package:redil/screens/canvas/canvas_foot.dart';
import 'package:redil/screens/canvas/canvas_surface.dart';
import 'package:redil/screens/canvas/goal_region.dart';
import 'package:redil/screens/level_route.dart';
import 'package:redil/screens/question_block.dart';
import 'package:redil/screens/strip_tile.dart';
import 'package:redil/screens/term_dials.dart';
import 'package:redil/screens/workspace_view.dart';
import 'package:redil/state/app_state.dart';
import 'package:redil/state/canvas_camera.dart';
import 'package:redil/state/canvas_model.dart';
import 'package:redil/state/goal_terms.dart';
import 'package:redil/state/media.dart';
import 'package:redil/state/workspace_goals.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/screen_helpers.dart';
import 'support/theme_switch.dart';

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
  return '{"type":"channel","channel":"nails","from":0,"start":true,"entries":[$entries]}';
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

final class _Calls {
  final back = <bool>[];
  final goals = <String>[];
  final decisions = <Decision>[];
  final terminals = <String>[];
  final links = <Uri>[];
  final corrections = <({String channel, String goal, String text})>[];
  int settings = 0;
  final agents = <String>[];
  final canvasAgents = <String>[];
  final terminated = <({String pane, String name})>[];
  final watched = <String>[];
  final unwatched = <String>[];
  final retried = <int>[];
  final deleted = <int>[];
  final older = <String>[];
  final olderRetried = <String>[];
  bool accepts = true;
}

/// The foot asks nothing of a host in these tests.
final class _Asks implements CanvasAsks {
  @override
  String? addNote(String text, {List<Attachment> media = const [], BroughtIn? brought, String? fileInto}) => null;

  @override
  void noteAct(List<String> notes, NoteAct act, {List<CanvasNote> kept = const []}) {}

  @override
  void forgetNote(String note) {}

  @override
  String? editNote(String note, String text, {List<Media> keep = const [], List<Attachment> media = const []}) => null;

  @override
  void retryNote(String note, {String? text, List<Attachment> more = const [], Set<int> without = const {}}) {}

  @override
  String? think(ThinkKind kind, List<String> notes) => null;

  @override
  String? retryThought(String thought, ThinkKind kind, List<String> notes) => null;

  @override
  void replyThought(String thought, String text) {}

  @override
  void goalAct(String goal, GoalAct act) {}

  @override
  void linkGoals(String a, String b, {bool unlink = false}) {}

  @override
  void dismissRefusal(int request) {}
}

WorkspaceScreen _view(AppState state, _Calls calls, {VoidCallback? onBack, CanvasMemory? memory}) =>
    WorkspaceScreen(
      memory: memory,
      state: state,
      workspaceId: 'w17',
      asks: (_) => _Asks(),
      onBack: onBack ?? () => calls.back.add(true),
      onOpenGoal: calls.goals.add,
      onDecide: (decision) {
        calls.decisions.add(decision);
        return calls.accepts;
      },
      onCorrect: (channel, goal, text) {
        calls.corrections.add((channel: channel, goal: goal, text: text));
        return calls.accepts;
      },
      onSettings: () => calls.settings++,
      onOpenAgent: (pane) => calls.agents.add(pane.id),
      onCanvasAgent: (pane) => calls.canvasAgents.add(pane.id),
      onTerminate: (pane, name) => calls.terminated.add((pane: pane, name: name)),
      onOpenTerminal: (pane) => calls.terminals.add(pane.id),
      openLink: (url) async => calls.links.add(url),
      onWatch: calls.watched.add,
      onUnwatch: calls.unwatched.add,
      onPost: (channel, text, {mentions = const [], terms, notes = const []}) => calls.accepts,
      onRetryPost: (post) => calls.retried.add(post.request),
      onDeletePost: (post) => calls.deleted.add(post.request),
      onRetry: () {},
      onReadOlder: calls.older.add,
      onRetryOlder: calls.olderRetried.add,
    );

Widget _app(Widget home) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(color: AtColors.bg, child: home),
    );

Future<_Calls> _mount(WidgetTester tester, AppState state) async {
  phone(tester);
  final calls = _Calls();
  await tester.pumpWidget(_app(_view(state, calls)));
  await tester.pump();
  return calls;
}

List<String> _ids(Iterable<WorkspaceGoal> goals) => [for (final goal in goals) goal.id];

/// From the fitted view a goal's head flies to it, so its inside can be read
/// and tapped.
Future<void> _zoomTo(WidgetTester tester, String head) async {
  await tester.pumpAndSettle();
  await tester.tap(find.bySemanticsLabel(head));
  await tester.pumpAndSettle();
}

const _head23 = 'goal 23, Reminder email before each booking, needs you · 1';
const _head24 = 'goal 24, Fix the footer, working';

const _task9 = '{"kind":"task","id":"9","goal":"23","by":$_hermes,"at":1795340060,"title":"Write the template",'
    '"state":"working","holder":{"kind":"agent","pane":"w17:p3","profile":"claude"}}';

Finder _tileFor(String pane) => find.byWidgetPredicate((widget) => widget is StripTile && widget.agent.id == pane);

double _endFill(WidgetTester tester) => (tester
        .widget<CustomPaint>(
          find.descendant(of: find.byKey(const ValueKey('end ring')), matching: find.byType(CustomPaint)),
        )
        .painter! as EndRingPainter)
    .share;

double _ringOpacity(WidgetTester tester) => tester.widget<Opacity>(find.byKey(const ValueKey('end ring'))).opacity;

Camera _camera(WidgetTester tester) => tester.widget<CanvasSurface>(find.byType(CanvasSurface)).controller.camera.value;

Finder _region(String goal) => find.byWidgetPredicate((widget) => widget is GoalRegion && widget.goal.id == goal);

/// How opaque a goal's inside is drawn.
double _inside(WidgetTester tester) => tester
    .widget<Opacity>(find
        .ancestor(
          of: find.ancestor(of: find.textContaining('#9 · working'), matching: find.byType(BlurSwap)),
          matching: find.byType(Opacity),
        )
        .first)
    .opacity;

/// Two fingers about [focal], [from] px apart each side, ending [to] apart;
/// they stay down.
Future<(TestGesture, TestGesture)> _pinch(WidgetTester tester, Offset focal, double from, double to) async {
  final one = await tester.startGesture(focal - Offset(from, 0), pointer: 1);
  final two = await tester.startGesture(focal + Offset(from, 0), pointer: 2);
  await one.moveTo(focal - Offset(to, 0));
  await two.moveTo(focal + Offset(to, 0));
  await tester.pump();
  return (one, two);
}

/// Empty canvas under the fitted view.
const _empty = Offset(200, 600);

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
    testWidgets('heads with where it is, then the canvas, with no box under it', (tester) async {
      final calls = await _mount(tester, _state());

      expect(find.text('nails'), findsWidgets);
      expect(find.text('// devbox [ pi ]'), findsOneWidget);
      expect(find.byType(CanvasSurface), findsOneWidget);
      expect(find.byType(GoalRegion), findsNWidgets(2), reason: 'a finished goal is off the canvas');
      expect(find.textContaining('new goal for nails', findRichText: true), findsNothing);
      expect(find.byType(TextField), findsNothing);
      expect(find.byType(TermDials), findsNothing);
      expect(calls.watched, ['nails']);

      await tester.pumpWidget(const SizedBox());
      expect(calls.unwatched, ['nails']);
    });

    testWidgets('draws as screenshots for review, led and with no lead', (tester) async {
      await _mount(tester, _state());
      await tester.pumpAndSettle();
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('workspace.png'));

      await tester.pumpWidget(const SizedBox());
      await _mount(tester, _state(led: false));
      await tester.pumpAndSettle();
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('workspace-no-lead.png'));
    });

    testWidgets("a lead's tile opens its terminal, with no peek", (tester) async {
      final calls = await _mount(tester, _state());
      await _zoomTo(tester, _head23);

      await tester.tap(find.bySemanticsLabel('hermes 01, working, leads goal 23'));
      expect(calls.canvasAgents, ['w17:p1']);
      expect(calls.agents, isEmpty);
    });

    group('an agent is terminated from its tile (decision CR)', () {
      testWidgets('a finger resting on fills the ring around it, then terminates', (tester) async {
        final calls = await _mount(tester, _state());
        await _zoomTo(tester, _head23);
        final at = tester.getCenter(_tileFor('w17:p2'));

        final finger = await tester.startGesture(at);
        await tester.pump(AtMotion.tHold + const Duration(milliseconds: 20));
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('Hold to terminate codex 01'), findsWidgets);
        expect(tester.getRect(find.byKey(const ValueKey('end bar'))).bottom, lessThan(at.dy - 40));
        expect(_endFill(tester), inExclusiveRange(0, 1));
        expect(_ringOpacity(tester), 1);
        expect((tester.getCenter(find.byKey(const ValueKey('end ring'))) - at).distance, lessThan(1));
        expect(calls.terminated, isEmpty);

        await tester.pump(tTerminate);
        expect(calls.terminated, [(pane: 'w17:p2', name: 'codex 01')]);
        expect(find.text('Terminating codex 01'), findsWidgets);
        await finger.up();
        await tester.pumpAndSettle();
        expect(calls.canvasAgents, isEmpty);
        await tester.pump(endActingFor);
        await tester.pumpAndSettle();
        expect(_ringOpacity(tester), 0);
      });

      testWidgets('moving past the slop carries the goal and draws the fill back', (tester) async {
        final calls = await _mount(tester, _state());
        await _zoomTo(tester, _head23);
        final before = tester.getTopLeft(_region('23'));

        final finger = await tester.startGesture(tester.getCenter(_tileFor('w17:p2')));
        await tester.pump(AtMotion.tHold + const Duration(milliseconds: 20));
        await tester.pump(const Duration(milliseconds: 400));
        await finger.moveBy(const Offset(40, 30));
        await tester.pump();
        expect(tester.getTopLeft(_region('23')), isNot(before));
        await tester.pump(tTerminate);
        expect(_endFill(tester), 0);
        expect(calls.terminated, isEmpty);
        await finger.up();
        await tester.pumpAndSettle();
      });

      testWidgets('lifting early terminates nothing and opens nothing', (tester) async {
        final calls = await _mount(tester, _state());
        await _zoomTo(tester, _head23);

        final finger = await tester.startGesture(tester.getCenter(_tileFor('w17:p2')));
        await tester.pump(AtMotion.tHold + const Duration(milliseconds: 500));
        await finger.up();
        await tester.pumpAndSettle();
        await tester.pump(tTerminate);

        expect(_endFill(tester), 0);
        expect(calls.terminated, isEmpty);
        expect(calls.canvasAgents, isEmpty);
      });

      testWidgets('a lead only lifts', (tester) async {
        final calls = await _mount(tester, _state());
        await _zoomTo(tester, _head23);

        final finger = await tester.startGesture(tester.getCenter(_tileFor('w17:p1').first));
        await tester.pump(AtMotion.tHold + const Duration(milliseconds: 20));
        await tester.pump(tTerminate);
        await finger.up();
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('end bar')), findsNothing);
        expect(calls.terminated, isEmpty);
      });

      testWidgets('an agent of no goal is terminated from its tile too', (tester) async {
        final calls = await _mount(tester, _state());
        await tester.pumpAndSettle();

        final finger = await tester.startGesture(tester.getCenter(_tileFor('w17:p3')));
        await tester.pump(AtMotion.tHold + const Duration(milliseconds: 20));
        await tester.pump(tTerminate);
        await finger.up();

        expect(calls.terminated, [(pane: 'w17:p3', name: 'claude 01')]);
        await tester.pump(endActingFor);
        await tester.pumpAndSettle();
      });

      testWidgets('the tile is dimmed red while asked, and a refusal says why at it for 4 s', (tester) async {
        final calls = await _mount(tester, _state());
        await _zoomTo(tester, _head23);
        final finger = await tester.startGesture(tester.getCenter(_tileFor('w17:p2')));
        await tester.pump(AtMotion.tHold + const Duration(milliseconds: 20));
        await tester.pump(tTerminate);
        await finger.up();

        final sent = _state().copyWith(
          termination: const TerminateSent(request: 1, pane: 'w17:p2', name: 'codex 01'),
        );
        await tester.pumpWidget(_app(_view(sent, calls)));
        expect(find.descendant(of: _tileFor('w17:p2'), matching: find.byKey(const ValueKey('terminate sent'))),
            findsOneWidget);

        final refused = _state().copyWith(
          termination: const TerminateRefused(pane: 'w17:p2', name: 'codex 01', reason: 'the pane is gone'),
        );
        await tester.pumpWidget(_app(_view(refused, calls)));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text('Not terminated · the pane is gone'), findsWidgets);
        expect(find.byKey(const ValueKey('terminate sent')), findsNothing);
        await tester.pump(endRefusedFor);
        await tester.pumpAndSettle();
        expect(find.text('Not terminated · the pane is gone').hitTestable(), findsNothing);
      });

      testWidgets('a screen reader asks twice, and so does Delete', (tester) async {
        final semantics = tester.ensureSemantics();
        final calls = await _mount(tester, _state());
        await _zoomTo(tester, _head23);
        final tile = find.semantics.byLabel('codex 01, needs you');

        tester.semantics.customAction(tile, const CustomSemanticsAction(label: 'Terminate'));
        await tester.pump();
        expect(calls.terminated, isEmpty);
        tester.semantics.customAction(tile, const CustomSemanticsAction(label: 'Press again to terminate'));
        await tester.pump();
        expect(calls.terminated, [(pane: 'w17:p2', name: 'codex 01')]);

        Focus.of(tester.element(find.descendant(of: _tileFor('w17:p2'), matching: find.byType(AgentSquare))))
            .requestFocus();
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.delete);
        await tester.pump();
        expect(calls.terminated, hasLength(1));
        await tester.sendKeyEvent(LogicalKeyboardKey.delete);
        await tester.pump();
        expect(calls.terminated, hasLength(2));
        await tester.pump(endActingFor);
        await tester.pumpAndSettle();
        semantics.dispose();
      });
    });

    testWidgets("from far a goal's head flies to it, and up close it opens the goal", (tester) async {
      final calls = await _mount(tester, _state());
      await _zoomTo(tester, _head24);
      expect(calls.goals, isEmpty);

      await tester.tap(find.bySemanticsLabel(_head24));
      expect(calls.goals, ['24']);
    });

    testWidgets('Channel settings sits at the head, and its slot stays when the host cannot read them', (tester) async {
      final calls = await _mount(tester, _state());
      await tester.tap(find.bySemanticsLabel('Channel settings'));
      expect(calls.settings, 1);
      final fit = tester.getRect(find.bySemanticsLabel('Show the whole workspace'));

      await tester.pumpWidget(const SizedBox());
      await _mount(tester, _state(board: false, led: true));
      expect(find.bySemanticsLabel('Channel settings'), findsNothing);
      expect(tester.getRect(find.bySemanticsLabel('Show the whole workspace')), fit);
    });

    testWidgets('with no lead it lists agents by name and says the first goal starts one', (tester) async {
      final calls = await _mount(tester, _state(led: false));

      expect(find.text('// agents · 3'), findsOneWidget);
      expect(find.byType(StripTile), findsNothing);
      expect(find.text('// 1 shell\n// no lead here yet. your first goal starts one.'), findsOneWidget);
      expect(find.byType(ListStart), findsOneWidget, reason: 'its first goal starts from a note');
      expect(find.text('Add a note'), findsOneWidget);
      expect(find.text(canvasHint), findsNothing, reason: 'nothing here to double-tap or drag');
      expect(find.byType(TextField), findsNothing);
      expect(find.byType(TermDials), findsNothing);
      await tester.tap(find.bySemanticsLabel('claude 01, tab 3, working'));
      expect(calls.agents, ['w17:p3']);
    });

    testWidgets('with no board there is no foot and no lead to promise', (tester) async {
      await _mount(tester, _state(board: false, led: false));

      expect(find.text('// agents · 3'), findsOneWidget);
      expect(find.text('// 1 shell'), findsOneWidget);
      expect(find.byType(ListStart), findsNothing);
    });

    testWidgets('while the log is on its way it claims nothing about a lead', (tester) async {
      await _mount(tester, _state(led: false, logged: false));

      expect(find.textContaining('no lead here yet'), findsNothing);
      expect(find.textContaining('// agents'), findsNothing);
      expect(find.byType(TextField), findsNothing, reason: 'it is drawn as a canvas until the log says there is no lead');
    });

    testWidgets('an unavailable board says so over the foot', (tester) async {
      final state = reduce(_state(led: false), _event('{"type":"channel_failed","channel":"nails","reason":"connection refused"}'));
      final calls = await _mount(tester, state);

      expect(find.textContaining('board unavailable · connection refused', findRichText: true), findsOneWidget);

      calls.watched.clear();
      await tester.tap(find.bySemanticsLabel('Retry'));
      expect(calls.watched, ['nails']);
    });

    testWidgets('while devbox is away no tile claims a state', (tester) async {
      await _mount(tester, _state(connection: Connection.reconnecting));

      await _zoomTo(tester, _head23);

      expect(find.byType(ConnectionLine), findsOneWidget);
      expect(find.bySemanticsLabel('codex 01, last seen'), findsOneWidget);
    });

    testWidgets('a gone workspace says so', (tester) async {
      final state = reduce(_state(), _event('{"type":"fleet","revision":4,"workspaces":[]}'));
      await _mount(tester, state);

      expect(find.text('This workspace is gone.'), findsOneWidget);
    });

    testWidgets('a long history builds no region off the screen (docs/workloop/PERFORMANCE.md)', (tester) async {
      final many = [
        for (var i = 100; i < 600; i++) _goal('$i', 'Open goal $i'),
      ];
      await _mount(tester, _state(log: _log(more: many), goals: ''));
      await tester.pumpAndSettle();

      expect(find.byType(GoalRegion).evaluate().length, inInclusiveRange(1, 40));
    });
  });

  group('the canvas (goal #8283)', () {
    AppState busy() => _state(log: _log(more: [_task9]));

    test('a question sits on its task, with its holder, and the count walks to it', () {
      final state = busy();
      final canvas = canvasModel(state, 'w17', workspaceModel(state, 'w17'));

      expect(canvas.goals.map((goal) => goal.id), ['23', '24']);
      final asked = canvas.goals.first.tasks.firstWhere((task) => task.id == '6');
      expect(asked.label, 'codex 01 asks · #6');
      expect(asked.words, 'Can I commit the migration?');
      expect(asked.agent?.id, 'w17:p2');
      expect(canvas.goals.first.tasks.firstWhere((task) => task.id == '9').label, '#9 · working · claude 01');
      expect(canvas.goals.first.lead?.id, 'w17:p1');
      expect(canvas.loose, isEmpty, reason: 'every agent is drawn in a goal');
      expect(canvas.finished.map((goal) => goal.id), ['20']);
      expect(canvas.asks.map((ask) => '${ask.goal}/${ask.task?.id}'), ['23/6']);
      expect(canvas.goals.where((goal) => goal.state == CanvasGoalState.stalled), isEmpty);
    });

    testWidgets('a drag moves it exactly as far as the finger', (tester) async {
      await _mount(tester, busy());
      await tester.pumpAndSettle();
      final start = tester.getTopLeft(_region('23'));

      final finger = await tester.startGesture(_empty);
      await finger.moveBy(const Offset(30, 40));
      await tester.pump();
      expect(tester.getTopLeft(_region('23')) - start, const Offset(30, 40));
      await finger.moveBy(const Offset(-10, 5), timeStamp: const Duration(milliseconds: 50));
      await tester.pump();
      expect(tester.getTopLeft(_region('23')) - start, const Offset(20, 45));
      await finger.up(timeStamp: const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(_region('23')) - start, const Offset(20, 45), reason: 'it had come to rest');
    });

    testWidgets('dragged or flung off the workspace, it resists and comes back to its edge', (tester) async {
      await _mount(tester, busy());
      await tester.pumpAndSettle();
      final canvas = tester.widget<CanvasSurface>(find.byType(CanvasSurface)).controller;
      final start = _camera(tester).offset;

      final finger = await tester.startGesture(_empty);
      await finger.moveBy(const Offset(0, -20));
      await finger.moveBy(const Offset(0, -1980), timeStamp: const Duration(milliseconds: 50));
      await tester.pump();
      expect(start.dy - _camera(tester).offset.dy, lessThan(1200), reason: 'past the edge a drag gives way');
      expect(canvas.kept(_camera(tester)), isNot(_camera(tester)));
      await finger.up(timeStamp: const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(canvas.kept(_camera(tester)), _camera(tester));

      for (var i = 0; i < 3; i++) {
        await tester.flingFrom(_empty, const Offset(300, 0), 5000);
        await tester.pumpAndSettle();
      }
      expect(canvas.kept(_camera(tester)), _camera(tester));
      expect(find.byType(GoalRegion), findsWidgets);
    });

    testWidgets('from far away fit frames the goals under the lens', (tester) async {
      await _mount(tester, busy());
      await tester.pumpAndSettle();

      expect(_camera(tester).scale, lessThan(0.85));
      final lens = tester.getRect(find.text('needs you')).bottom;
      for (final goal in ['23', '24']) {
        expect(tester.getRect(_region(goal)).top, greaterThan(lens));
      }
    });

    testWidgets('a flick carries on, and a finger catches it where it is', (tester) async {
      await _mount(tester, busy());
      await tester.pumpAndSettle();
      final start = _camera(tester).offset;

      await tester.flingFrom(_empty, const Offset(0, -100), 1200);
      final released = _camera(tester).offset;
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 100));
      expect(_camera(tester).offset.dy, lessThan(released.dy));
      expect(released.dy, lessThan(start.dy));

      final finger = await tester.startGesture(_empty);
      final caught = _camera(tester).offset;
      await tester.pump(const Duration(milliseconds: 300));
      expect(_camera(tester).offset, caught);
      await finger.up(timeStamp: const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(_camera(tester).offset, caught);
    });

    testWidgets('two fingers zoom about the point between them', (tester) async {
      await _mount(tester, busy());
      await tester.pumpAndSettle();
      final before = _camera(tester);
      const focal = Offset(206, 400);

      final (one, two) = await _pinch(tester, focal, 50, 75);
      final now = _camera(tester);
      expect(now.scale, closeTo(before.scale * 1.5, 1e-6));
      final surface = tester.getTopLeft(find.byType(CanvasSurface));
      expect(
        (now.toScreen(before.toWorld(focal - surface)) - (focal - surface)).distance,
        lessThan(0.01),
      );
      await one.up();
      await two.up();
      await tester.pumpAndSettle();
    });

    testWidgets('the detail hands over to the summary with the pinch itself, no time passing', (tester) async {
      await _mount(tester, busy());
      await _zoomTo(tester, _head23);
      expect(_camera(tester).scale, 1);
      expect(_inside(tester), 1);

      final (one, two) = await _pinch(tester, const Offset(206, 400), 100, 80);
      expect(_inside(tester), closeTo(0.6, 1e-6));
      await two.moveTo(const Offset(206 + 65, 400));
      await one.moveTo(const Offset(206 - 65, 400));
      await tester.pump();
      expect(_inside(tester), 0);
      await two.moveTo(const Offset(206 + 100, 400));
      await one.moveTo(const Offset(206 - 100, 400));
      await tester.pump();
      expect(_inside(tester), 1, reason: 'spreading back brings the detail back');
      await one.up();
      await two.up();
      await tester.pumpAndSettle();
    });

    testWidgets('the lens is only there from far, and dims what it is not looking for', (tester) async {
      await _mount(tester, busy());
      await tester.pumpAndSettle();
      double dimmed(String goal) => tester
          .widget<Opacity>(find.descendant(
            of: find.ancestor(of: _region(goal), matching: find.byType(LensDim)),
            matching: find.byType(Opacity),
          ).first)
          .opacity;

      await tester.tap(find.text('needs you'));
      await tester.pump();
      expect(dimmed('23'), 1);
      expect(dimmed('24'), lensDim);

      await _zoomTo(tester, _head23);
      final lens = find.ancestor(of: find.text('needs you'), matching: find.byType(Opacity)).first;
      expect(tester.widget<Opacity>(lens).opacity, 0);
      expect(dimmed('24'), 1, reason: 'up close nothing is dimmed');
    });

    testWidgets('from far a tap anywhere in a goal goes to it', (tester) async {
      await _mount(tester, busy());
      await tester.pumpAndSettle();

      await tester.tapAt(tester.getRect(_region('24')).bottomCenter - const Offset(0, 6));
      await tester.pumpAndSettle();

      expect(_camera(tester).scale, 1);
      expect(tester.getCenter(_region('24')).dx, closeTo(206, 1));
    });

    testWidgets('fit frames the workspace again, and a finger catches the flight', (tester) async {
      await _mount(tester, busy());
      await tester.pumpAndSettle();
      final fitted = _camera(tester);
      await _zoomTo(tester, _head23);

      await tester.tap(find.bySemanticsLabel('Show the whole workspace'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 60));
      final flying = _camera(tester);
      expect(flying.scale, inExclusiveRange(fitted.scale, 1));
      final finger = await tester.startGesture(_empty);
      await tester.pump(const Duration(milliseconds: 300));
      expect(_camera(tester), flying);
      await finger.up();
      await tester.pumpAndSettle();

      await tester.tap(find.bySemanticsLabel('Show the whole workspace'));
      await tester.pumpAndSettle();
      expect(_camera(tester), fitted);
    });

    testWidgets('the count in the head takes you to the question and docks it', (tester) async {
      await _mount(tester, busy());
      await tester.pumpAndSettle();

      await tester.tap(find.bySemanticsLabel('1 question. Go through them, questions first.'));
      await tester.pumpAndSettle();

      expect(_camera(tester).scale, 1);
      final task = find.bySemanticsLabel('codex 01 asks about task 6: Can I commit the migration?. Open the question.');
      expect(tester.getCenter(task).dx, closeTo(206, 1));
      expect(find.byType(QuestionBlock), findsOneWidget);
    });

    testWidgets('a task with a question docks it; any other opens steer, which posts into its goal', (tester) async {
      final calls = await _mount(tester, busy());
      await _zoomTo(tester, _head23);

      await tester.tap(find.text('Can I commit the migration?'));
      await tester.pumpAndSettle();
      expect(find.byType(QuestionBlock), findsOneWidget);
      expect(calls.goals, isEmpty);

      await tester.tap(find.bySemanticsLabel('task 9, Write the template, working. Steer it.'));
      await tester.pumpAndSettle();
      expect(find.text('#9 · working · claude 01 · in #23'), findsOneWidget);
      expect(find.textContaining("hermes 01, #23's lead, reads it", findRichText: true), findsOneWidget);
      await tester.enterText(find.byType(TextField).last, 'Use the new copy');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('Send the correction'));
      await tester.pumpAndSettle();

      expect(calls.corrections, [(channel: 'nails', goal: '23', text: '#9: Use the new copy')]);
      expect(find.text('#9 · working · claude 01 · in #23'), findsNothing);
    });

    testWidgets('a large goal folds done and waiting tasks on the canvas and opens them in a sheet', (tester) async {
      final doneTasks = [
        for (var i = 101; i <= 106; i++)
          '{"kind":"task","id":"$i","by":{"kind":"agent","pane":"p1","profile":"hermes-1"},"at":${1795340100 + i},"goal":"23","title":"Done step $i","state":"done"}',
      ];
      final waitingTasks = [
        for (var i = 201; i <= 204; i++)
          '{"kind":"task","id":"$i","by":{"kind":"agent","pane":"p1","profile":"hermes-1"},"at":${1795340200 + i},"goal":"23","title":"Queued step $i","state":"waiting"}',
      ];
      final state = _state(
        log: _log(more: [
          ...doneTasks,
          '{"kind":"task","id":"9","by":{"kind":"agent","pane":"p1","profile":"hermes-1"},"at":1795340180,"goal":"23","title":"Write the template","state":"working","holder":{"kind":"agent","pane":"p3","profile":"claude-1"}}',
          ...waitingTasks,
        ]),
      );
      await _mount(tester, state);
      await _zoomTo(tester, _head23);

      // Active tasks stay inline; quiet groups fold to 1-line summary rows.
      expect(find.text('Can I commit the migration?'), findsOneWidget);
      expect(find.text('Write the template'), findsOneWidget);
      expect(find.text('6 done'), findsOneWidget);
      expect(find.text('4 waiting'), findsOneWidget);
      expect(find.text('Done step 101'), findsNothing);
      expect(find.text('Queued step 201'), findsNothing);

      // Tapping a fold opens the sheet with its tasks; tapping a task steers it.
      await tester.tap(find.bySemanticsLabel('6 done tasks. Open list.'));
      await tester.pumpAndSettle();
      expect(find.text('// #23 · 6 done'), findsOneWidget);
      expect(find.text('Done step 101'), findsOneWidget);

      await tester.tap(find.text('Done step 101'));
      await tester.pumpAndSettle();
      expect(find.text('// #23 · 6 done'), findsNothing);
      expect(find.text('#101 · done · in #23'), findsOneWidget);
    });

    testWidgets('with reduced motion drags still track, and nothing carries on or flies', (tester) async {
      phone(tester);
      await tester.pumpWidget(_app(Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: _view(busy(), _Calls()),
        ),
      )));
      await tester.pump();
      final fitted = _camera(tester);

      await tester.flingFrom(_empty, const Offset(0, -100), 1500);
      final released = _camera(tester);
      expect(released.offset.dy, lessThan(fitted.offset.dy));
      await tester.pump(const Duration(milliseconds: 200));
      expect(_camera(tester), released);

      await tester.tap(find.bySemanticsLabel('Show the whole workspace'));
      expect(_camera(tester), fitted);
    });

    testWidgets('coming back soon puts you where you were', (tester) async {
      phone(tester);
      final memory = CanvasMemory();
      await tester.pumpWidget(_app(_view(busy(), _Calls(), memory: memory)));
      await tester.pumpAndSettle();
      await tester.dragFrom(_empty, const Offset(50, 30));
      await tester.pumpAndSettle();
      final left = _camera(tester);

      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(_app(_view(busy(), _Calls(), memory: memory)));
      await tester.pump();

      expect(_camera(tester), left);
    });

    testWidgets('a theme switched while it is open leaves no colour behind', (tester) async {
      await switchesWhileOpen(tester, () => _app(_view(busy(), _Calls())), darkPath: 'workspace-dark.png');
    });

    testWidgets('moving the camera builds no region again', (tester) async {
      await _mount(tester, busy());
      await tester.pumpAndSettle();
      final built = tester.widget(_region('23'));

      await tester.dragFrom(_empty, const Offset(40, 20));
      await tester.pumpAndSettle();

      expect(identical(tester.widget(_region('23')), built), isTrue);
    });

    testWidgets('fits a 360px phone and large text with nothing overflowing', (tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 1.6;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(_app(_view(busy(), _Calls())));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.tap(find.bySemanticsLabel(_head23));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  group('older tasks (decision BN)', () {
    String short() => _log().replaceFirst('"from":0,"start":true', '"from":3,"start":false');

    testWidgets('an open goal whose tasks lie before the pages read asks for the page before', (tester) async {
      final calls = await _mount(tester, _state(log: short()));
      await tester.pumpAndSettle();
      expect(calls.older, contains('nails'), reason: 'the controller asks once per oldest message');
    });

    testWidgets('with the whole log read nothing is asked for', (tester) async {
      final calls = await _mount(tester, _state());
      await tester.pumpAndSettle();
      expect(calls.older, isEmpty);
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

  group('a new goal on its way (decision CL)', () {
    testWidgets('one stands on the canvas as its region, and nothing of it over the foot', (tester) async {
      final terms = const TermsChoice(access: Access.full).at(DateTime(2026, 11, 26, 10, 12));
      final state = postSent(_state(), PendingPost(request: 9, channel: 'nails', text: 'Add a footer link', terms: terms));
      await _mount(tester, state);
      await tester.pumpAndSettle();

      final region = find.byType(StartingRegion);
      expect(find.descendant(of: region, matching: find.text('// starting…')), findsOneWidget);
      expect(find.descendant(of: region, matching: find.text('Add a footer link')), findsOneWidget);
      expect(find.byType(PendingPostBlock), findsNothing);
      expect(find.text(termsCaption(terms)), findsNothing);
    });

    testWidgets('one that did not go keeps its words, with another try and its removal', (tester) async {
      final failed = const PendingPost(request: 41, channel: 'nails', text: 'Ship it.').failed('no link');
      final calls = await _mount(tester, _state().copyWith(mutations: Mutations.empty.add(failed)));
      await tester.pumpAndSettle();
      tester.widget<CanvasSurface>(find.byType(CanvasSurface)).controller.zoomInto('g41', still: true);
      await tester.pumpAndSettle();

      expect(find.text('// not sent · text kept'), findsOneWidget);
      await tester.tap(find.text('Try again'));
      await tester.tap(find.text('Delete'));
      expect(calls.retried, [41]);
      expect(calls.deleted, [41]);
    });

    testWidgets('a goal that lands lights its region once', (tester) async {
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
      await tester.pump();

      final region = find.byWidgetPredicate((widget) => widget is GoalRegion && widget.goal.id == '30');
      expect(tester.widget<GoalRegion>(region).lit, isTrue);
      expect(find.descendant(of: region, matching: find.byType(LightOnce)), findsOneWidget);
      await tester.pump(aeLight);
      await tester.pumpAndSettle();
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
      final finger = await tester.startGesture(const Offset(100, 28));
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
      await tester.timedDragFrom(const Offset(100, 28), const Offset(90, 0), const Duration(seconds: 1));
      await tester.pumpAndSettle();

      expect(view, findsOneWidget);
      expect(tester.getTopLeft(view).dx, 0);
    });

    testWidgets('a short flick lands', (tester) async {
      await push(tester);
      await tester.flingFrom(const Offset(100, 28), const Offset(90, 0), 1500);
      await tester.pumpAndSettle();

      expect(view, findsNothing);
    });

    testWidgets('a swipe on the canvas pans it instead', (tester) async {
      await push(tester);
      await tester.flingFrom(const Offset(200, 400), const Offset(200, 0), 1500);
      await tester.pumpAndSettle();

      expect(view, findsOneWidget);
      expect(tester.getTopLeft(view).dx, 0);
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
