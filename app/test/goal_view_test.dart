import 'dart:async';
import 'dart:convert';

import 'package:redil/design/tokens.dart';
import 'package:redil/proto/json.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/screens/goal_view.dart';
import 'package:redil/screens/mention_list.dart';
import 'package:redil/screens/question_block.dart';
import 'package:redil/state/app_state.dart';
import 'package:redil/state/goal_conversation.dart';
import 'package:redil/state/media.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/arrival.dart';
import 'support/screen_helpers.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _you = {'kind': 'you'};
const _lead = {'kind': 'agent', 'pane': 'w17:p1', 'profile': 'hermes'};
const _worker = {'kind': 'agent', 'pane': 'w17:p2', 'profile': 'codex'};

Map<String, Object?> _pane(String id, int tab, String harness, String status, Map<String, Object?> member) => {
      'id': id,
      'tab': tab,
      'kind': {'kind': 'agent', 'harness': {'name': harness}, 'status': status, 'completion_seq': 1, 'state_change_seq': 1},
      'title': 'Send the reminder',
      'size': {'cols': 120, 'rows': 40},
      'seen': false,
      'member': member,
    };

Map<String, Object?> _question(String task, String text, int at) => {'task': task, 'by': _worker, 'text': text, 'at': at};

Map<String, Object?> _fleet(List<Map<String, Object?>> questions) => {
      'type': 'fleet',
      'revision': 3,
      'workspaces': [
        {
          'id': 'w17',
          'label': 'nails',
          'repo': 'nails',
          'linked_worktree': false,
          'path': '/home/aguxez/workspace/nails',
          'panes': [
            _pane('w17:p1', 1, 'hermes', 'working', {'lead': true}),
            _pane('w17:p2', 2, 'codex', 'blocked', {'worker_of': 'w17:p1', 'hold': '6'}),
          ],
          'channel': {
            'id': 'nails',
            'on_hold': questions.length,
            'in_play': 1,
            'goals': [
              {'id': '23', 'title': 'Reminder email before each booking', 'state': 'working', 'lead': _lead, 'done': 1, 'tasks': 3, 'questions': questions},
            ],
          },
        },
      ],
    };

Map<String, Object?> _goal({
  String state = 'working',
  int tasks = 3,
  Map<String, Object?> more = const {},
}) =>
    {
      'kind': 'goal',
      'id': '23',
      'by': _you,
      'at': 100,
      'text': 'Reminder email before each booking\nSend it a day ahead.',
      'state': state,
      'tasks': tasks,
      'lead': _lead,
      ...more,
    };

Map<String, Object?> _task(
  String id,
  String state, {
  String title = 'Add reminder_at',
  Map<String, Object?>? holder = _worker,
  Map<String, Object?> more = const {},
}) =>
    {'kind': 'task', 'id': id, 'goal': '23', 'by': _lead, 'at': 110, 'title': title, 'state': state, 'holder': ?holder, ...more};

Map<String, Object?> _hold(String text, int at, {bool answered = false}) =>
    {'by': _worker, 'text': text, 'at': at, if (answered) 'answered': true};

Map<String, Object?> _said(String id, int at, Map<String, Object?> by, String text, {String thread = '23'}) =>
    {'kind': 'message', 'id': id, 'by': by, 'at': at, 'text': text, 'thread': thread};

final _plan = [
  _task('5', 'done', title: 'Write the email', holder: _lead, more: {'result': 'template added'}),
  _task('6', 'blocked', more: {'hold': _hold('Can I commit the migration?', 130)}),
  _task('7', 'waiting', title: 'Schedule it', holder: null, more: {'needs': ['6']}),
];

List<Map<String, Object?>> _entries({List<Map<String, Object?>>? tasks, Map<String, Object?>? goal}) => [
      goal ?? _goal(),
      ...tasks ?? _plan,
      _said('30', 120, _lead, 'I split it into three tasks.'),
      _said('31', 121, _worker, 'The migration is written.', thread: '6'),
    ];

ServerEvent _event(Object line) => ServerEvent(ServerMsg.fromJson(jsonObject(line is String ? line : jsonEncode(line))));

AppState _state({
  List<Map<String, Object?>>? entries,
  List<Map<String, Object?>>? questions,
  bool logged = true,
  bool start = true,
}) {
  var state = reduce(const AppState(), _event(_welcome));
  state = reduce(state, _event(_fleet(questions ?? [_question('6', 'Can I commit the migration?', 130)])));
  if (logged) {
    state = reduce(state, _event({'type': 'channel', 'channel': 'nails', 'from': 0, 'start': start, 'entries': entries ?? _entries()}));
  }
  return reduce(state, const ConnectionEvent(Connection.live));
}

typedef _Posted = ({String text, String thread, bool resume, String? agrees, HardLineAnswer? hardline});

final class _Calls {
  int back = 0;
  int older = 0;
  final agents = <String>[];
  final terminals = <String>[];
  final posts = <_Posted>[];
  final media = <List<Attachment>>[];
  final resumed = <String>[];
  final marked = <int>[];
}

Widget _view(
  AppState state,
  _Calls calls, {
  DateTime? read,
  String? asked,
  Future<List<Attachment>?> Function(BuildContext, List<Attachment>)? pickMedia,
}) =>
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(
        color: AtColors.bg,
        child: GoalScreen(
          state: state,
          workspaceId: 'w17',
          goalId: '23',
          asked: asked,
          onBack: () => calls.back++,
          onOpenAgent: (pane) => calls.agents.add(pane.id),
          onOpenTerminal: (pane) => calls.terminals.add(pane.id),
          onWatch: (_) {},
          onUnwatch: (_) {},
          onPost: (channel, text, {required thread, mentions = const [], media = const [], resume = false, agrees, hardline}) {
            calls.posts.add((text: text, thread: thread, resume: resume, agrees: agrees, hardline: hardline));
            calls.media.add(media);
            return true;
          },
          pickMedia: pickMedia ?? (_, _) async => null,
          onResume: (_, task) {
            calls.resumed.add(task);
            return true;
          },
          onRetryPost: (_) {},
          onDeletePost: (_) {},
          onRetry: () {},
          readAt: (_, _) => read,
          onRead: (_, _, at) => calls.marked.add(at.millisecondsSinceEpoch ~/ 1000),
          onReadOlder: (_) => calls.older++,
        ),
      ),
    );

Future<_Calls> _mount(WidgetTester tester, AppState state, {DateTime? read, _Calls? calls}) async {
  phone(tester);
  final held = calls ?? _Calls();
  await tester.pumpWidget(_view(state, held, read: read));
  await tester.pumpAndSettle();
  return held;
}

Finder _text(String text) => find.text(text, findRichText: true);

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  group('the head and the plan (decision CK)', () {
    testWidgets('names its workspace, number, title, state, lead and terms; Back goes up', (tester) async {
      final terms = {'done': 'pr', 'access': 'branch', 'ask': 'right_away'};
      final calls = await _mount(tester, _state(entries: _entries(goal: _goal(more: {'terms': terms}))));

      expect(_text('nails › #23'), findsOneWidget);
      expect(_text('Reminder email before each booking'), findsOneWidget);
      expect(_text('needs you · lead hermes 01'), findsOneWidget);
      expect(_text('PR for my review · on the branch · no rush · asks right away'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Back to the workspace'));
      expect(calls.back, 1);
    });

    testWidgets('the plan unfolds, and a task to its notes and its agent', (tester) async {
      final calls = await _mount(tester, _state());

      expect(_text('// tasks · 1 of 3 done'), findsOneWidget);
      expect(_text('1 needs you'), findsOneWidget);
      expect(_text('Schedule it'), findsNothing);

      await _tap(tester, _text('// tasks · 1 of 3 done'));
      expect(_text('Schedule it'), findsOneWidget);
      expect(_text('waiting · #6'), findsOneWidget);
      expect(_text('finished · hermes 01'), findsOneWidget);

      await _tap(tester, _text('Add reminder_at'));
      expect(_text('The migration is written.'), findsOneWidget);
      await _tap(tester, _text('codex 01 ›'));
      expect(calls.agents, ['w17:p2']);

      await _tap(tester, _text('Schedule it'));
      expect(_text('// nothing said yet'), findsOneWidget);
    });

    test('the summary reads needs you, then working, all done, waiting', () {
      PlanSummary of(List<String> states, {Set<String> waiting = const {}}) => planSummary(
            [
              for (final (i, state) in states.indexed)
                (task: ChannelEntry.fromJson(_task('$i', state)) as ChannelTask, notes: const <TaskNote>[]),
            ],
            waiting: waiting,
          );

      expect(of(['blocked', 'blocked'], waiting: {'0', '1'}).words, '2 need you');
      expect(of(['working', 'working', 'done']).words, '2 working');
      expect(of(['done', 'done']).words, 'all done');
      expect(of(['blocked', 'done']).words, 'waiting', reason: 'a parked question is not in the dock');
    });

    testWidgets('a goal with no tasks says its lead is planning them', (tester) async {
      await _mount(tester, _state(entries: [_goal(tasks: 0)], questions: []));

      expect(_text('// hermes 01 is planning the tasks'), findsOneWidget);
      expect(find.byType(QuestionBlock), findsNothing);
    });
  });

  group('the conversation', () {
    testWidgets('your goal, the lead by name, and where a question was asked', (tester) async {
      final calls = await _mount(tester, _state());

      expect(find.textContaining('Send it a day ahead.', findRichText: true), findsOneWidget);
      expect(_text('hermes 01 · lead'), findsOneWidget);
      expect(_text('I split it into three tasks.'), findsOneWidget);
      expect(_text('The migration is written.'), findsNothing, reason: 'a task\'s notes stay in the plan');
      expect(_text('codex 01 asked about #6 · waiting for you, below'), findsOneWidget);
      await _tap(tester, _text('hermes 01 · lead'));
      expect(calls.agents, ['w17:p1']);
    });

    testWidgets('an answered hard line reads as what you did, and a direct message as written', (tester) async {
      await _mount(
        tester,
        _state(
          questions: [],
          entries: [
            ..._entries(tasks: [_task('6', 'working', more: {'hold': _hold('Force-push?', 130, answered: true)})]),
            _said('40', 140, _you, 'allowed once: force-push. Run it again; it is allowed one time.', thread: '6'),
            {
              'kind': 'host',
              'at': 150,
              'did': {'kind': 'wrote', 'goal': '23', 'task': '6', 'worker': 'w17:p2', 'name': 'codex 01', 'words': 'use staging'},
            },
          ],
        ),
      );

      expect(_text('codex 01 asked about #6'), findsOneWidget);
      expect(_text('you allowed #6 · hermes 01 carries on'), findsOneWidget);
      expect(_text('you wrote to codex 01 directly · “use staging”'), findsOneWidget);
      expect(find.textContaining('allowed once', findRichText: true), findsNothing);
    });

    test("the host's replies to a hard line read back", () {
      expect(hardReply('denied'), (allowed: false, words: ''));
      expect(hardReply('denied: not today'), (allowed: false, words: 'not today'));
      expect(hardReply('widened for this goal: force-push. Carry on.\nbe careful'), (allowed: true, words: 'be careful'));
      expect(hardReply('allow it'), isNull);
    });

    testWidgets('marks what is new since you left', (tester) async {
      await _mount(tester, _state(), read: DateTime.fromMillisecondsSinceEpoch(110 * 1000));

      expect(find.textContaining('since you left', findRichText: true), findsOneWidget);
    });
  });

  group('the docked question', () {
    testWidgets('a board hold takes Resume or a reply into its task', (tester) async {
      final calls = await _mount(tester, _state());

      expect(_text('codex 01 asks · #6 Add reminder_at'), findsOneWidget);
      await tester.tap(find.text('Reply'));
      await tester.pumpAndSettle();
      expect(_text('reply · #6 codex 01'), findsOneWidget);
      await tester.enterText(find.byType(EditableText), 'Yes, commit it');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('Send the reply'));
      await tester.pumpAndSettle();
      expect(calls.posts, [(text: 'Yes, commit it', thread: '6', resume: true, agrees: null, hardline: null)]);

      await tester.tap(find.text('Resume'));
      expect(calls.resumed, ['6']);
    });

    testWidgets('hard lines queue oldest first, and an answer brings the next', (tester) async {
      final entries = _entries(
        goal: _goal(more: {
          'hardline': {'task': '6', 'kind': 'force-push', 'words': 'May I force-push the branch?', 'at': 130},
        }),
        tasks: [
          _task('6', 'blocked', more: {'hold': _hold('force-push', 130)}),
          _task('7', 'blocked', title: 'Schedule it', more: {'hold': _hold('Which hour?', 135)}),
        ],
      );
      final state = _state(entries: entries, questions: [_question('6', 'force-push', 130), _question('7', 'Which hour?', 135)]);
      final calls = await _mount(tester, state);

      expect(_text('1 of 2 · codex 01 asks · #6 Add reminder_at'), findsOneWidget);
      expect(_text('May I force-push the branch?'), findsOneWidget);
      expect(find.text('Widen access for #23'), findsOneWidget);
      await tester.tap(find.text('Allow'));
      expect(calls.posts, [(text: '', thread: '6', resume: false, agrees: null, hardline: HardLineAnswer.allowOnce)]);

      final answered = postSent(
        state,
        const PendingPost(request: 1, channel: 'nails', text: '', thread: '6', hardline: HardLineAnswer.allowOnce),
      );
      await tester.pumpWidget(_view(viewOf(answered), calls));
      await tester.pumpAndSettle();

      expect(_text('codex 01 asks · #7 Schedule it'), findsOneWidget);
      expect(_text('you allowed #6 · hermes 01 carries on'), findsOneWidget);
      expect(_text('codex 01 asked about #6'), findsOneWidget);
    });

    testWidgets("a notification's question is docked first, and the oldest after it is answered", (tester) async {
      final tasks = [
        _task('6', 'blocked', more: {'hold': _hold('Can I commit the migration?', 130)}),
        _task('7', 'blocked', title: 'Schedule it', more: {'hold': _hold('Which hour?', 135)}),
      ];
      final questions = [_question('6', 'Can I commit the migration?', 130), _question('7', 'Which hour?', 135)];
      phone(tester);
      final calls = _Calls();
      await tester.pumpWidget(_view(_state(entries: _entries(tasks: tasks), questions: questions), calls, asked: '7'));
      await tester.pumpAndSettle();

      expect(_text('1 of 2 · codex 01 asks · #7 Schedule it'), findsOneWidget);
      await tester.tap(find.text('Resume'));
      expect(calls.resumed, ['7']);

      final answered = [tasks.first, _task('7', 'working', title: 'Schedule it', more: {'hold': _hold('Which hour?', 135, answered: true)})];
      await tester.pumpWidget(_view(_state(entries: _entries(tasks: answered), questions: [questions.first]), calls, asked: '7'));
      await tester.pumpAndSettle();
      expect(_text('codex 01 asks · #6 Add reminder_at'), findsOneWidget);
    });

    final two = [
      _task('6', 'blocked', more: {'hold': _hold('Can I commit the migration?', 130)}),
      _task('7', 'blocked', title: 'Schedule it', more: {'hold': _hold('Which hour?', 135)}),
    ];
    final both = [_question('6', 'Can I commit the migration?', 130), _question('7', 'Which hour?', 135)];
    final secondOnly = [two.last];

    Future<void> answerFirst(WidgetTester tester, _Calls calls) =>
        tester.pumpWidget(_view(_state(entries: _entries(tasks: secondOnly), questions: [both.last]), calls));

    Future<void> resume(WidgetTester tester) => tester.tap(find.text('Resume'), warnIfMissed: false);

    testWidgets('the next question comes out of a blur in the same frame, deaf for a moment', (tester) async {
      final calls = await _mount(tester, _state(entries: _entries(tasks: two), questions: both));
      expect(_text('1 of 2 · codex 01 asks · #6 Add reminder_at'), findsOneWidget);
      expect(arrived(tester), isNull, reason: 'the first is simply there');

      await answerFirst(tester, calls);
      expect(_text('codex 01 asks · #7 Schedule it'), findsOneWidget);
      expect(_text('Can I commit the migration?'), findsNothing, reason: 'the old words leave at once');
      expect(arrived(tester), 0);
      expect(frameAroundArrival, findsOneWidget);
      final height = tester.getSize(find.byType(QuestionBlock)).height;
      await resume(tester);

      await tester.pump(const Duration(milliseconds: 100));
      expect(arrived(tester), inExclusiveRange(0, 1));
      await tester.pump(const Duration(milliseconds: 150));
      expect(arrived(tester), 1);
      expect(tester.getSize(find.byType(QuestionBlock)).height, height, reason: 'the height snaps');
      await resume(tester);
      expect(calls.resumed, isEmpty, reason: 'a second tap meant for the first');

      await tester.pump(const Duration(milliseconds: 20));
      await resume(tester);
      expect(calls.resumed, ['7']);
    });

    testWidgets('a first question grows in with no blur-in of its own', (tester) async {
      final calls = await _mount(
        tester,
        _state(questions: [], entries: _entries(tasks: [_task('6', 'working')])),
      );

      await tester.pumpWidget(_view(_state(), calls));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.byType(QuestionBlock), findsOneWidget);
      expect(arrived(tester), isNull);
      await tester.pumpAndSettle();
      await resume(tester);
      expect(calls.resumed, ['6']);
    });

    testWidgets('under reduced motion the next question is there at once, still deaf for a moment', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      final calls = await _mount(tester, _state(entries: _entries(tasks: two), questions: both));

      await answerFirst(tester, calls);
      expect(arrived(tester), 1);
      await resume(tester);
      expect(calls.resumed, isEmpty);

      await tester.pump(const Duration(milliseconds: 270));
      await resume(tester);
      expect(calls.resumed, ['7']);
    });

    testWidgets('the dock closes once nothing waits', (tester) async {
      final calls = await _mount(tester, _state());

      await tester.pumpWidget(_view(
        _state(questions: [], entries: _entries(tasks: [_task('6', 'working', more: {'hold': _hold('Can I commit the migration?', 130, answered: true)})])),
        calls,
      ));
      await tester.pumpAndSettle();

      expect(find.byType(QuestionBlock), findsNothing);
    });
  });

  group('the box', () {
    testWidgets('says who receives and replies into the goal', (tester) async {
      final calls = await _mount(tester, _state());

      expect(_text('reply to #23 · hermes 01 leads it'), findsOneWidget);
      expect(_text('Reply to the goal'), findsOneWidget);
      await tester.enterText(find.byType(EditableText), 'Keep it small');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('Send the reply'));
      expect(calls.posts, [(text: 'Keep it small', thread: '23', resume: false, agrees: null, hardline: null)]);
    });
  });

  group('a hardware Enter', () {
    testWidgets('on a desktop sends, Shift+Enter adds a line, and an open mention list takes it first', (tester) async {
      final calls = await _mount(tester, _state(questions: []));
      final box = find.byType(EditableText);
      await tester.tap(box);
      final controller = tester.widget<EditableText>(box).controller;

      await tester.enterText(box, '@');
      await tester.pump();
      expect(find.byType(MentionList), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(controller.text, matches(r'^@.+ $'));
      expect(calls.posts, isEmpty);

      await tester.enterText(box, 'one');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(controller.text, 'one\n');
      expect(calls.posts, isEmpty);

      await tester.enterText(box, 'Keep it small');
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(calls.posts.map((post) => post.text), ['Keep it small']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('on a phone is left to the box, which adds a line', (tester) async {
      final calls = await _mount(tester, _state(questions: []));
      final box = find.byType(EditableText);
      await tester.tap(box);
      await tester.enterText(box, 'Keep it small');
      await tester.pump();
      expect(await tester.sendKeyEvent(LogicalKeyboardKey.enter), isFalse);
      expect(calls.posts, isEmpty);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  });

  group('a goal that rests, stalls or ends (decision BY)', () {
    final agreed = {
      'terms': {'done': 'pr', 'access': 'branch', 'ask': 'right_away'},
      'readback': {'id': '30', 'agreed': 125},
    };

    testWidgets('a working one keeps what agents said behind details', (tester) async {
      await _mount(tester, _state(questions: [], entries: [_goal(tasks: 0, more: agreed), _said('30', 120, _lead, 'I will open a PR.'), _said('33', 126, _lead, 'Started.')]));

      expect(_text('Nothing needs you.'), findsOneWidget);
      expect(_text('Started.'), findsNothing);
      await _tap(tester, _text('details'));
      expect(_text('Started.'), findsOneWidget);
    });

    testWidgets('a finished one shows its receipt and says no lead leads it', (tester) async {
      final done = _goal(state: 'done', tasks: 0, more: {...agreed, 'result': 'merged into main', 'receipt': {'commit': '0d41b2eaa'}});
      await _mount(tester, _state(questions: [], entries: [done]));

      expect(_text('finished · lead hermes 01 · merged into main'), findsOneWidget);
      expect(_text('Merged into main'), findsOneWidget);
      expect(_text('reply to #23'), findsOneWidget);
      expect(find.textContaining('planning the tasks', findRichText: true), findsNothing);
    });

    testWidgets("a stalled one offers its lead's terminal", (tester) async {
      final calls = await _mount(tester, _state(questions: [], entries: [_goal(tasks: 0, more: {'stalled': true})]));

      expect(_text('stalled · lead hermes 01'), findsOneWidget);
      expect(_text('hermes 01 stopped without finishing.'), findsOneWidget);
      await _tap(tester, find.text('Open the terminal'));
      expect(calls.terminals, ['w17:p1']);
    });
  });

  group('what was read is kept (decision BK)', () {
    testWidgets("leaving records the newest moment on screen, in the board's time", (tester) async {
      final calls = await _mount(tester, _state(questions: [], entries: [_goal(tasks: 0), _said('30', 120, _lead, 'Started.')]));
      await tester.pumpWidget(const SizedBox());
      expect(calls.marked, [120]);
    });

    testWidgets('leaving before the log came records nothing', (tester) async {
      final calls = await _mount(tester, _state(logged: false));
      await tester.pumpWidget(const SizedBox());
      expect(calls.marked, isEmpty);
    });

    testWidgets('putting the phone away records only while the goal is on top', (tester) async {
      final calls = await _mount(tester, _state(questions: [], entries: [_goal(tasks: 0), _said('30', 120, _lead, 'Started.')]));
      void away() {
        for (final s in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
          tester.binding.handleAppLifecycleStateChanged(s);
        }
        for (final s in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
          tester.binding.handleAppLifecycleStateChanged(s);
        }
      }

      away();
      expect(calls.marked, [120]);
      unawaited(tester.state<NavigatorState>(find.byType(Navigator))
          .push(MaterialPageRoute<void>(builder: (_) => const SizedBox())));
      await tester.pumpAndSettle();
      away();
      expect(calls.marked, [120], reason: 'a page over the goal is what you are reading');
    });
  });

  group('a goal the log does not hold', () {
    testWidgets('is read back to, under its title', (tester) async {
      final calls = await _mount(tester, _state(entries: [], start: false));

      expect(_text('Reminder email before each booking'), findsOneWidget);
      expect(calls.older, greaterThan(0));
      expect(calls.back, 0);
    });

    testWidgets('leads back once the whole log lacks it', (tester) async {
      final calls = await _mount(tester, _state(entries: [], questions: []));

      expect(calls.back, 1);
    });
  });

  testWidgets('image-only reply in a goal sends without text', (tester) async {
    phone(tester);
    final calls = _Calls();
    final photo = Attachment(
      id: 'a' * 64,
      ext: 'jpg',
      kind: MediaKind.photo,
      size: 4,
      read: () async => Uint8List.fromList([1, 2, 3, 4]),
      preview: MediaPreview(bytes: Uint8List(0), width: 10, height: 10),
    );
    await tester.pumpWidget(_view(_state(), calls, pickMedia: (_, _) async => [photo]));
    await tester.pumpAndSettle();

    final box = find.byType(TextField);
    final rect = tester.getRect(box);
    await tester.dragFrom(rect.centerRight - const Offset(10, 0), const Offset(-80, 0));
    await tester.pumpAndSettle();
    await _tap(tester, find.bySemanticsLabel('Attach media or files'));
    await _tap(tester, _text('Media'));

    expect(find.bySemanticsLabel('Remove photo'), findsOneWidget);
    await _tap(tester, find.bySemanticsLabel('Send the reply'));

    expect(calls.posts, hasLength(1));
    expect(calls.posts.single.text, isEmpty);
    expect(calls.media.single, [photo]);
    expect(find.bySemanticsLabel('Remove photo'), findsNothing);
  });
}
