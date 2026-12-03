import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/canvas/canvas_surface.dart';
import 'package:agent_terminal/screens/canvas/dock_panel.dart';
import 'package:agent_terminal/screens/question_controls.dart';
import 'package:agent_terminal/screens/workspace_view.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/attention.dart';
import 'package:agent_terminal/state/canvas_acts.dart';
import 'package:agent_terminal/state/canvas_camera.dart';
import 'package:agent_terminal/state/canvas_model.dart';
import 'package:agent_terminal/state/workspace_goals.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/screen_helpers.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _hermes = '{"kind":"agent","pane":"w17:p1","profile":"hermes"}';
const _codex = '{"kind":"agent","pane":"w17:p2","profile":"codex"}';

/// When the channel was last read here, Unix seconds.
const _read = 1795340400;

String _agent(String id, int tab, String harness, String status, [String member = '']) =>
    '{"id":"$id","tab":$tab,"kind":{"kind":"agent","harness":{"name":"$harness"},"status":"$status",'
    '"completion_seq":1,"state_change_seq":1},"title":"Send the reminder","size":{"cols":120,"rows":40},'
    '"seen":false${member.isEmpty ? '' : ',"member":$member'}}';

const _question =
    '{"id":"23","title":"Reminder email","state":"working","lead":$_hermes,"done":1,"tasks":4,'
    '"questions":[{"task":"6","by":$_codex,"text":"Can I force-push the branch?","at":1795340100}]}';

String _quiet(String id, String title, {int done = 0, int tasks = 0}) =>
    '{"id":"$id","title":"$title","state":"working","lead":$_hermes,"done":$done,"tasks":$tasks}';

String _fleet({bool asks = true}) {
  final panes = [
    _agent('w17:p1', 1, 'hermes', 'working', '{"lead":true}'),
    _agent('w17:p2', 2, 'codex', asks ? 'blocked' : 'working', '{"worker_of":"w17:p1"${asks ? ',"hold":"6"' : ''}}'),
  ].join(',');
  final goals = [if (asks) _question, _quiet('24', 'Fix the footer', done: 1, tasks: 3), _quiet('25', 'Move the cron job')].join(',');
  return '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
      '"linked_worktree":false,"path":"/home/u/nails","panes":[$panes],'
      '"channel":{"id":"nails","on_hold":1,"in_play":2,"goals":[$goals]}}]}';
}

String _goal(String id, String text, {String state = 'working', String more = ''}) =>
    '{"kind":"goal","id":"$id","by":{"kind":"you"},"at":17953400$id,"text":"$text","state":"$state",'
    '"tasks":${id == '23' ? 4 : 0},"lead":$_hermes$more}';

String _log({bool asks = true}) {
  final entries = [
    _goal('20', 'Ship the export', state: 'done', more: ',"finished_at":1795340010'),
    _goal('21', 'Draft the replies', state: 'done', more: ',"finished_at":1795340020'),
    if (asks) ...[
      _goal('23', 'Reminder email',
          more: ',"hardline":{"task":"6","kind":"force-push",'
              r'"words":"Can I force-push the branch?\nIts old commits hold a key.","at":1795340100}'),
      '{"kind":"task","id":"6","goal":"23","by":$_hermes,"at":1795340050,"title":"Add reminder_at","state":"blocked",'
          '"holder":$_codex,"hold":{"by":$_codex,"text":"Can I force-push the branch?","at":1795340100}}',
    ],
    _goal('24', 'Fix the footer', more: ',"stalled":true'),
    _goal('25', 'Move the cron job'),
  ].join(',');
  return '{"type":"channel","channel":"nails","from":0,"start":true,"entries":[$entries]}';
}

GoalStanding _standing(
  String id,
  String title, {
  TaskState state = TaskState.working,
  bool stalled = false,
  Waits? waits,
  PullRequest? pr,
  String? result,
  int? finishedAt,
  int movedAt = _read - 100,
  List<Move> moves = const [],
}) =>
    GoalStanding(
      id: id,
      title: title,
      state: state,
      at: _read - 1000,
      stalled: stalled,
      parked: null,
      waits: waits,
      reviewed: null,
      fresh: waits != null,
      finishedAt: finishedAt,
      result: result,
      pr: pr,
      movedAt: movedAt,
      moves: moves,
    );

const _pr = PullRequest(number: 61, url: 'https://example.test/pr/61', state: PullState.open);

CanvasMsg _canvas({bool asks = true, bool stalled = true, bool reviews = true, bool moved = true}) => CanvasMsg(
      channel: 'nails',
      canvas: WorkspaceCanvas(goals: [
        if (reviews) ...[
          _standing('20', 'Ship the export',
              state: TaskState.done, waits: Waits.review, pr: _pr, finishedAt: _read - 7200),
          _standing('21', 'Draft the replies',
              state: TaskState.done, waits: Waits.read, result: 'Four drafts', finishedAt: _read - 3600),
        ],
        if (asks) _standing('23', 'Reminder email'),
        _standing('24', 'Fix the footer', stalled: stalled, movedAt: _read - 5000),
        _standing('25', 'Move the cron job',
            movedAt: moved ? _read + 60 : _read - 60,
            moves: const [Move(at: _read + 60, what: Moved.done, task: '9')]),
      ]),
    );

ServerEvent _event(String line) => ServerEvent(ServerMsg.fromJson(jsonObject(line)));

AppState _state({
  bool asks = true,
  bool stalled = true,
  bool reviews = true,
  bool moved = true,
  Connection connection = Connection.live,
  List<Decision> held = const [],
}) {
  var state = reduce(const AppState(), _event(_welcome));
  state = reduce(state, _event(_fleet(asks: asks)));
  state = reduce(state, _event(_log(asks: asks)));
  state = reduce(state, ServerEvent(_canvas(asks: asks, stalled: stalled, reviews: reviews, moved: moved)));
  state = reduce(state, ConnectionEvent(connection));
  for (final (i, decision) in held.indexed) {
    state = state.copyWith(
      mutations: state.mutations.add(switch (decision) {
        AnswerDecision() => Held(id: 900 + i, decision: decision),
        GoalDecision(:final channel, :final goal, :final act) =>
          GoalActing(id: 900 + i, channel: channel, goal: goal, act: act, at: _read),
      }),
    );
  }
  return state;
}

CanvasModel _model(AppState state) => canvasModel(state, 'w17', workspaceModel(state, 'w17'));

Attention _attention(AppState state, [AttentionMemory? memory]) =>
    attentionOf(state, 'nails', _model(state), memory ?? AttentionMemory(), since: (_) => _read);

List<String> _walk(Attention attention) => [
      for (final item in attention.walk)
        switch (item) {
          AskWaiting(:final ask) => 'ask ${ask.task?.id}',
          StallWaiting(:final goal) => 'stall ${goal.id}',
          ReviewWaiting(:final standing) => 'review ${standing.id}',
          MovedWaiting(:final goal) => 'moved ${goal.id}',
        },
    ];

final class _Calls {
  final decisions = <Decision>[];
  final goals = <String>[];
  final terminals = <String>[];
  final links = <Uri>[];
  int backs = 0;
}

Widget _app(AppState state, _Calls calls, CanvasMemory memory) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(
        color: AtColors.bg,
        child: WorkspaceScreen(
          memory: memory,
          state: state,
          workspaceId: 'w17',
          readAt: (_, _) => DateTime.fromMillisecondsSinceEpoch(_read * 1000),
          onBack: () => calls.backs++,
          onOpenGoal: calls.goals.add,
          onDecide: (decision) {
            calls.decisions.add(decision);
            return true;
          },
          openLink: (url) async => calls.links.add(url),
          onCorrect: (_, _, _) => true,
          onOpenAgent: (_) {},
          onOpenTerminal: (pane) => calls.terminals.add(pane.id),
          onWatch: (_) {},
          onUnwatch: (_) {},
          onPost: (_, _, {mentions = const [], media = const [], terms, notes = const []}) => true,
          onRetryPost: (_) {},
          onDeletePost: (_) {},
          onRetry: () {},
        ),
      ),
    );

Future<_Calls> _mount(WidgetTester tester, AppState state, {CanvasMemory? memory}) async {
  phone(tester);
  final calls = _Calls();
  await tester.pumpWidget(_app(state, calls, memory ?? CanvasMemory()));
  await tester.pumpAndSettle();
  return calls;
}

Finder get _count => find.bySemanticsLabel(RegExp(r'Go through them, questions first\.$'));

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _open(WidgetTester tester) => _tap(tester, _count);

/// Puts off what the dock shows and goes on, [times] over.
Future<void> _skip(WidgetTester tester, int times) async {
  for (var i = 0; i < times; i++) {
    await _tap(tester, find.text('Later'));
    await _tap(tester, find.text('Next'));
  }
}

Finder get _panel => find.byType(DockGrab);

Matcher _hardLine(HardLineAnswer answer, [String words = '']) => isA<HardLineDecision>()
    .having((d) => d.task, 'task', '6')
    .having((d) => d.goal, 'goal', '23')
    .having((d) => d.answer, 'answer', answer)
    .having((d) => d.words, 'words', words);

Matcher _act(String goal, GoalAct act) =>
    isA<GoalDecision>().having((d) => d.goal, 'goal', goal).having((d) => d.act, 'act', act);

void main() {
  group('the queue', () {
    test('goes through questions, what went quiet, what waits on review, then what moved', () {
      final attention = _attention(_state());

      expect(_walk(attention), ['ask 6', 'stall 24', 'review 20', 'review 21', 'moved 25']);
      expect(attention.waiting, 4);
      expect(attention.moved.single.news, '#9 done');
      expect(attentionSaid(attention), '1 question, 1 stalled, 2 to review, 1 moved');
    });

    test('puts what you put off after everything else, questions still first', () {
      final state = _state();
      final memory = AttentionMemory();
      final first = _attention(state, memory);
      memory
        ..putOff(first.reviews.first.key)
        ..putOff(first.stalls.single.key)
        ..putOff(first.asks.single.key);

      expect(_walk(_attention(state, memory)), ['review 21', 'moved 25', 'ask 6', 'stall 24', 'review 20']);
    });

    test('what moved reads in one line', () {
      final standing = _standing('25', 'Move the cron job', moves: const [
        Move(at: _read - 10, what: Moved.done, task: '8'),
        Move(at: _read + 10, what: Moved.asked, task: '9'),
        Move(at: _read + 20, what: Moved.started, task: '10'),
        Move(at: _read + 30, what: Moved.asked, task: '11'),
      ]);

      expect(newsSince(standing, _read), '#10 started · 2 questions');
      expect(newsSince(standing, _read + 40), 'it moved');
    });

    test('a movement you have been to is not news again', () {
      final state = _state();
      final memory = AttentionMemory()..saw('25', _read + 60);

      expect(_attention(state, memory).moved, isEmpty);
    });

    test('what waits to be sent is no longer asked for', () {
      final state = _state(connection: Connection.offline, held: const [
        HardLineDecision(
          channel: 'nails',
          goal: '23',
          task: '6',
          answer: HardLineAnswer.allowOnce,
          asked: (words: 'Can I force-push the branch?', at: 1795340100),
        ),
        GoalDecision(channel: 'nails', goal: '24', act: GoalAct.nudge),
        GoalDecision(channel: 'nails', goal: '20', act: GoalAct.reviewed),
      ]);
      final model = _model(state);

      expect(_walk(_attention(state)), ['review 21', 'moved 25']);
      expect(model.goal('23')?.tasks.firstWhere((task) => task.id == '6').label,
          '#6 · waiting · you allowed · sends when back');
      expect(model.goal('23')?.word, 'working');
      expect(model.goal('24')?.word, 'stalled · nudge sends when back');
    });

    test('an answer stays unsent once its question is gone or has changed', () {
      HardLineDecision to(String words, {int? at = 1795340100}) => HardLineDecision(
            channel: 'nails',
            goal: '23',
            task: '6',
            answer: HardLineAnswer.allowOnce,
            asked: (words: words, at: at),
          );

      expect(stillAsked(_state(), to('Can I force-push the branch?')), isTrue);
      expect(stillAsked(_state(), to('Can I force-push the branch?\nIts old commits hold a key.')), isTrue,
          reason: 'when it was asked says it is the same question');
      expect(stillAsked(_state(), to('Can I force-push the branch?', at: 1795340000)), isFalse);
      expect(stillAsked(_state(), to('Can I force-push the branch?', at: null)), isTrue);
      expect(stillAsked(_state(), to('Can I merge?', at: null)), isFalse);
      expect(stillAsked(reduce(_state(), _event(_fleet(asks: false))), to('Can I force-push the branch?')), isTrue,
          reason: 'a goal the summary no longer lists is left to the host');
    });

    test('what is left reads in one line', () {
      final state = _state(asks: false, stalled: false, reviews: false, moved: false);

      expect(leftLine(state, 'nails', _model(state), _attention(state)), 'nothing needs you · 2 working');
    });

    test('an act on a goal is drawn until the host shows it, and says why it did not take', () {
      var state = _state();
      state = state.copyWith(
        mutations: state.mutations.add(GoalActing(id: 7, channel: 'nails', goal: '24', act: GoalAct.nudge, at: _read, sent: true)),
      );
      expect(_model(viewOf(state)).goal('24')?.state, CanvasGoalState.working);

      final refused = reduce(state, const ServerEvent(CanvasActFailedMsg(request: 7, reason: 'goal #24 has no lead to nudge')));
      expect(_model(viewOf(refused)).goal('24')?.state, CanvasGoalState.stalled);
      expect(_model(viewOf(refused)).goal('24')?.refused?.reason, 'goal #24 has no lead to nudge');

      var taken = reduce(state, const ServerEvent(CanvasActedMsg(request: 7)));
      expect(taken.mutations.of<GoalActing>().single.done, isTrue);
      taken = reduce(taken, ServerEvent(_canvas(stalled: false)));
      expect(taken.mutations.of<GoalActing>(), isEmpty);
    });
  });

  for (final width in [360.0, 412.0]) {
    testWidgets('at ${width.toInt()} wide a task reads what you steered in full', (tester) async {
      tester.view.physicalSize = Size(width, 780);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final state = _state(connection: Connection.offline, held: const [
        HardLineDecision(
          channel: 'nails',
          goal: '23',
          task: '6',
          answer: HardLineAnswer.deny,
          words: 'Rebase instead',
          asked: (words: 'Can I force-push the branch?', at: 1795340100),
        ),
      ]);
      for (final scale in [1.0, 1.3]) {
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(MediaQuery(
          data: MediaQueryData(size: Size(width, 780), textScaler: TextScaler.linear(scale)),
          child: _app(state, _Calls(), CanvasMemory()),
        ));
        await tester.pumpAndSettle();
        final surface = tester.widget<CanvasSurface>(find.byType(CanvasSurface));
        final region = surface.controller.layout.regions['23']!;
        surface.controller.jump(Camera.placing(region.topLeft, const Offset(10, 8), 1));
        await tester.pumpAndSettle();

        final said = find.text('you steered · sends when back');
        expect(said, findsOneWidget);
        final paragraph = tester.renderObject<RenderParagraph>(said);
        expect(paragraph.didExceedMaxLines, isFalse);
        expect(paragraph.getMaxIntrinsicWidth(double.infinity), lessThanOrEqualTo(paragraph.size.width + 0.5));
        final words = tester.getRect(said);
        expect(words.right, lessThanOrEqualTo(width));
        expect(words.top, greaterThanOrEqualTo(tester.getRect(find.text('#6 · waiting')).bottom - 0.5));
        expect(tester.takeException(), isNull);
        if (scale == 1) {
          await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/canvas-task-${width.toInt()}.png'));
        }
      }
    });
  }

  group('the dock', () {
    testWidgets('draws as screenshots for review', (tester) async {
      Future<void> shot(String name) =>
          expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/dock-$name.png'));

      await _mount(tester, _state());
      await _open(tester);
      await shot('question');
      await _tap(tester, find.text('Allow'));
      await shot('answered');

      await tester.pumpWidget(const SizedBox());
      await _mount(tester, _state(asks: false));
      await _open(tester);
      await shot('stalled');
      await _skip(tester, 1);
      await shot('review');
    });

    testWidgets('the head counts what waits, and what only moved reads as moved', (tester) async {
      await _mount(tester, _state());
      expect(find.bySemanticsLabel('1 question, 1 stalled, 2 to review, 1 moved. Go through them, questions first.'),
          findsOneWidget);
      expect(find.text('4'), findsOneWidget);

      await _mount(tester, _state(asks: false, stalled: false, reviews: false));
      expect(find.text('1 moved'), findsOneWidget);
    });

    testWidgets('a question is answerable cold, and an answer offers what comes next', (tester) async {
      final calls = await _mount(tester, _state());
      await _open(tester);

      expect(find.text('codex 01 asks · #6 Add reminder_at'), findsOneWidget);
      expect(find.text('#23 Reminder email'), findsOneWidget);
      expect(find.text('Send the reminder'), findsWidgets);
      expect(find.text('past its terms · it asks before going on'), findsOneWidget);
      await _tap(tester, find.text('Allow'));

      expect(calls.decisions, [_hardLine(HardLineAnswer.allowOnce)]);
      expect((calls.decisions.single as HardLineDecision).asked, (words: 'Can I force-push the branch?', at: 1795340100));
      expect(find.text('allowed · codex 01 carries on'), findsOneWidget);
      expect(find.textContaining('next · #24 stalled · quiet'), findsOneWidget);
      await _tap(tester, find.text('Next'));
      expect(find.text('Nudge'), findsOneWidget);
    });

    testWidgets('a question takes a no, and words for what to do instead', (tester) async {
      final calls = await _mount(tester, _state());
      await _open(tester);
      await _tap(tester, find.text('Deny'));
      expect(calls.decisions, [_hardLine(HardLineAnswer.deny)]);
      expect(find.text('denied · codex 01 is told'), findsOneWidget);

      await _open(tester);
      await _tap(tester, find.text('Steer'));
      expect(find.textContaining("hermes 01, #23's lead, is told", findRichText: true), findsOneWidget);
      await tester.enterText(find.descendant(of: find.byType(ReplyField), matching: find.byType(TextField)), 'Open a new branch');
      await tester.pump();
      await _tap(tester, find.descendant(of: find.byType(ReplyField), matching: find.bySemanticsLabel('Send')));

      expect(calls.decisions.last, _hardLine(HardLineAnswer.deny, 'Open a new branch'));
      expect(find.text('steered · codex 01 has your words'), findsOneWidget);
    });

    testWidgets('a hold that is no hard line is resumed or replied to', (tester) async {
      var state = _state();
      state = reduce(state, _event(_log().replaceFirst(RegExp(r',"hardline":\{[^}]*\}'), '')));
      final calls = await _mount(tester, state);
      await _open(tester);
      expect(find.text('past its terms · it asks before going on'), findsNothing);
      await _tap(tester, find.text('Resume'));
      expect(calls.decisions.single, isA<LiftDecision>().having((d) => d.words, 'words', isNull));
      expect(find.text('resumed · codex 01 carries on'), findsOneWidget);

      await _open(tester);
      await _tap(tester, find.text('Reply'));
      await tester.enterText(find.descendant(of: find.byType(ReplyField), matching: find.byType(TextField)), 'Go ahead');
      await tester.pump();
      await _tap(tester, find.descendant(of: find.byType(ReplyField), matching: find.bySemanticsLabel('Send')));
      expect(calls.decisions.last, isA<LiftDecision>().having((d) => d.words, 'words', 'Go ahead'));
    });

    testWidgets("an agent's own prompt is answered on its card", (tester) async {
      final state = reduce(
        _state(asks: false, stalled: false, reviews: false, moved: false),
        _event(_fleet(asks: false).replaceFirst('"status":"working","completion_seq":1,"state_change_seq":1},"title":"Send the reminder","size":{"cols":120,"rows":40},"seen":false,"member":{"worker_of"',
            '"status":"blocked","completion_seq":1,"state_change_seq":1},"title":"Send the reminder","size":{"cols":120,"rows":40},"seen":false,"member":{"worker_of"')),
      );
      final asked = reduce(state,
          _event('{"type":"asked","pane":"w17:p2","episode":1,"text":"Run this command?","kind":{"kind":"approve","command":"git push"}}'));
      final calls = await _mount(tester, asked);
      await _open(tester);

      expect(find.text('codex 01 asks'), findsOneWidget);
      expect(find.textContaining('git push', findRichText: true), findsOneWidget);
      expect(find.text('Steer'), findsNothing);
      await _tap(tester, find.text('Allow'));
      expect(calls.decisions.single,
          isA<PaneDecision>().having((d) => d.pane, 'pane', 'w17:p2').having((d) => d.episode, 'episode', 1));
    });

    testWidgets('a prompt that could not be read goes to the terminal', (tester) async {
      final state = reduce(
        _state(asks: false, stalled: false, reviews: false, moved: false),
        _event(_fleet(asks: false).replaceFirst('"status":"working","completion_seq":1,"state_change_seq":1},"title":"Send the reminder","size":{"cols":120,"rows":40},"seen":false,"member":{"worker_of"',
            '"status":"blocked","completion_seq":1,"state_change_seq":1},"title":"Send the reminder","size":{"cols":120,"rows":40},"seen":false,"member":{"worker_of"')),
      );
      final calls = await _mount(tester, state);
      await _open(tester);
      await _tap(tester, find.text('Open terminal'));

      expect(calls.terminals, ['w17:p2']);
      expect(_panel, findsNothing);
    });

    testWidgets('an act the host refused says so on its card, with the reason', (tester) async {
      var state = _state(asks: false);
      for (final (request, goal, act) in const [(7, '24', GoalAct.nudge), (8, '20', GoalAct.reviewed)]) {
        state = state.copyWith(
          mutations: state.mutations.add(GoalActing(id: request, channel: 'nails', goal: goal, act: act, at: _read, sent: true)),
        );
      }
      state = reduce(state, const ServerEvent(CanvasActFailedMsg(request: 7, reason: 'goal #24 has no lead to nudge')));
      state = reduce(state, const ServerEvent(CanvasActFailedMsg(request: 8, reason: 'goal #20 waits on nothing')));
      await _mount(tester, viewOf(state));
      await _open(tester);

      expect(find.text("// #24 wasn't nudged"), findsOneWidget);
      expect(find.text('goal #24 has no lead to nudge'), findsOneWidget);
      await _skip(tester, 1);
      expect(find.text("// #20 wasn't marked reviewed"), findsOneWidget);
      expect(find.text('goal #20 waits on nothing'), findsOneWidget);
    });

    testWidgets('Later sends a card to the back of the queue', (tester) async {
      final calls = await _mount(tester, _state());
      await _open(tester);
      await _tap(tester, find.text('Later'));

      expect(calls.decisions, isEmpty);
      expect(find.text('later · it waits at the back of the queue'), findsOneWidget);
      expect(find.textContaining('next · #24 stalled'), findsOneWidget);
    });

    testWidgets('a stalled goal says where it stopped and offers four ways on', (tester) async {
      for (final (button, act, said) in const [
        ('Nudge', GoalAct.nudge, 'nudged · hermes 01 picks up where it stopped'),
        ('Restart', GoalAct.restart, 'restarted · hermes 01 reads the plan and goes on'),
        ('Park', GoalAct.park, 'parked · #24 is on the shelf, nothing lost'),
      ]) {
        final calls = await _mount(tester, _state(asks: false));
        await _open(tester);
        expect(find.textContaining('#24 Fix the footer stalled · quiet'), findsOneWidget);
        expect(find.text('hermes 01 stopped without finishing or asking.'), findsOneWidget);
        expect(find.text('2 of 3 tasks open · nothing lost'), findsOneWidget);
        expect(find.text('Later'), findsOneWidget);

        await _tap(tester, find.text(button));
        expect(calls.decisions, [_act('24', act)]);
        expect(find.text(said), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      }
    });

    testWidgets('finished work waits for a review, with its PR in the browser', (tester) async {
      final calls = await _mount(tester, _state(asks: false, stalled: false));
      await _open(tester);

      expect(find.textContaining('1 of 2 · ready for your review · finished'), findsOneWidget);
      expect(find.text('your review; nothing merges without you'), findsOneWidget);
      expect(find.text('The work is done. PR #61 waits on your review.'), findsOneWidget);
      await _tap(tester, find.text('Open PR #61'));
      expect(calls.links, [Uri.parse('https://example.test/pr/61')]);
      await _tap(tester, find.text('Mark reviewed'));
      expect(calls.decisions, [_act('20', GoalAct.reviewed)]);
      expect(find.text('reviewed · #20 Ship the export moves to the shelf'), findsOneWidget);
    });

    testWidgets('drafts wait to be read, and open as their goal', (tester) async {
      final calls = await _mount(tester, _state(asks: false, stalled: false));
      await _open(tester);
      await _skip(tester, 1);

      expect(find.text('Four drafts'), findsOneWidget);
      expect(find.text('your read, before anything goes out'), findsOneWidget);
      await _tap(tester, find.text('Mark read'));
      expect(calls.decisions, [_act('21', GoalAct.reviewed)]);
      expect(find.text('read · #21 Draft the replies is off your list'), findsOneWidget);
    });

    testWidgets('Open the drafts goes to the goal and shuts the dock', (tester) async {
      final calls = await _mount(tester, _state(asks: false, stalled: false));
      await _open(tester);
      await _skip(tester, 1);
      await _tap(tester, find.text('Open the drafts'));

      expect(calls.goals, ['21']);
      expect(_panel, findsNothing);
    });

    testWidgets('what moved is shown on the canvas, one goal a card, and the foot keeps what is left', (tester) async {
      await _mount(tester, _state(asks: false, stalled: false, reviews: false));
      await _open(tester);

      expect(find.textContaining('moved · '), findsWidgets);
      expect(find.text('#9 done'), findsOneWidget);
      final camera = tester.widget<CanvasSurface>(find.byType(CanvasSurface)).controller.camera.value;
      expect(camera.scale, 1);
      await _tap(tester, find.text('Done'));

      expect(_panel, findsNothing);
      expect(find.text('nothing needs you · 2 working'), findsOneWidget);
      expect(_count, findsNothing, reason: 'a visit clears the mark');
    });

    testWidgets('something starting to wait leaves Done under the thumb whole', (tester) async {
      final memory = CanvasMemory();
      phone(tester);
      await tester.pumpWidget(_app(_state(asks: false, stalled: false, reviews: false), _Calls(), memory));
      await tester.pumpAndSettle();
      await _open(tester);
      final done = find.ancestor(of: find.text('Done'), matching: find.byType(AtButton));
      final before = tester.getRect(done);

      await tester.pumpWidget(_app(_state(asks: false, reviews: false), _Calls(), memory));
      await tester.pumpAndSettle();

      expect(find.text('Next'), findsNothing);
      expect(tester.getRect(done), before);
    });

    testWidgets('answers given away from devbox say they send when it is back', (tester) async {
      final calls = await _mount(tester, _state(connection: Connection.offline));
      expect(find.text('offline'), findsOneWidget);
      await _open(tester);
      await _tap(tester, find.text('Allow'));

      expect(calls.decisions, [_hardLine(HardLineAnswer.allowOnce)]);
      expect(find.text('allowed · sends when back'), findsOneWidget);
      await _tap(tester, find.text('Next'));
      await _tap(tester, find.text('Nudge'));
      expect(find.text('nudged · sends when back'), findsOneWidget);
    });

    testWidgets('back from the tunnel the foot says how it went, for a while', (tester) async {
      phone(tester);
      final memory = CanvasMemory();
      final away = _state(connection: Connection.offline);
      await tester.pumpWidget(_app(away, _Calls(), memory));
      await tester.pumpWidget(_app(
        reduce(away, const ConnectionEvent(Connection.live)).copyWith(sentBack: const SentBack(seq: 1, sent: 2, stale: 1)),
        _Calls(),
        memory,
      ));
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('back online · 2 sent · 1 no longer asked'), findsOneWidget);

      await tester.pump(backSaidFor);
      await tester.pumpAndSettle();
      expect(find.textContaining('back online'), findsNothing);
    });

    testWidgets('a finger carries it down 1:1, and a short pull springs back', (tester) async {
      await _mount(tester, _state());
      await _open(tester);
      final rest = tester.getTopLeft(_panel);

      final finger = await tester.startGesture(tester.getCenter(_panel));
      await finger.moveBy(const Offset(0, 30));
      await finger.moveBy(const Offset(0, 30), timeStamp: const Duration(milliseconds: 100));
      await tester.pump();
      final held = tester.getTopLeft(_panel);
      expect(held.dy, greaterThan(rest.dy + 25));
      await finger.moveBy(const Offset(0, 10), timeStamp: const Duration(milliseconds: 200));
      await tester.pump();
      expect(tester.getTopLeft(_panel).dy - held.dy, closeTo(10, 0.5));
      await finger.up(timeStamp: const Duration(milliseconds: 700));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(_panel).dy, closeTo(rest.dy, 1));

      await tester.fling(_panel, const Offset(0, 80), 1500);
      await tester.pumpAndSettle();
      expect(_panel, findsNothing);
    });

    testWidgets('Back and Escape shut it before they leave the canvas', (tester) async {
      final calls = await _mount(tester, _state());
      await _open(tester);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(_panel, findsNothing);

      await _open(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(_panel, findsNothing);
      expect(calls.backs, 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      expect(calls.backs, 1);
    });

    testWidgets('fits a 360px phone and large text with nothing overflowing', (tester) async {
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 1.6;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(_app(_state(), _Calls(), CanvasMemory()));
      await tester.pumpAndSettle();
      await _open(tester);

      expect(tester.takeException(), isNull);
      await _tap(tester, find.text('Later'));
      for (var i = 0; i < 4; i++) {
        await _tap(tester, find.text('Next'));
        expect(tester.takeException(), isNull);
        if (find.text('Later').evaluate().isEmpty) break;
        await _tap(tester, find.text('Later'));
      }
      expect(tester.takeException(), isNull);
    });
  });
}
