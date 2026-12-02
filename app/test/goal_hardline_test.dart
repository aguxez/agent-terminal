import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/channel.dart';
import 'package:agent_terminal/screens/conversation.dart';
import 'package:agent_terminal/screens/goal_calm.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/screen_helpers.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

String _pane(String id, int tab, String harness, String member) =>
    '{"id":"$id","tab":$tab,"kind":{"kind":"agent","harness":{"name":"$harness"},"status":"working",'
    '"completion_seq":1,"state_change_seq":1},"title":"","size":{"cols":120,"rows":40},"seen":false,"member":$member}';

final _fleet = '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails-development","panes":['
    '${_pane('w17:p3G', 1, 'hermes', '{"lead":true}')},'
    '${_pane('w17:pZ1', 2, 'codex', '{"worker_of":"w17:p3G"}')}'
    '],"channel":{"id":"nails","on_hold":0,"in_play":1}}]}';

const _lead = '{"kind":"agent","pane":"w17:p3G","profile":"hermes-2"}';
const _codex = '{"kind":"agent","pane":"w17:pZ1","profile":"codex"}';
const _back = 1795344720;
const _terms = '{"done":"pr","access":"branch","back":$_back,"ask":"at_back"}';
const _asking = '"hardline":{"task":"44","kind":"force-push","words":"May I force-push goal-40?"}';
const _parked = '"hardline":{"task":"44","kind":"force-push","words":"May I force-push goal-40?","parked":true,"until":$_back}';

String _goal({String state = 'working', String? hardline, String? receipt}) =>
    '{"kind":"goal","id":"40","by":{"kind":"you"},"at":1795340060,"text":"Let customers cancel.","state":"$state",'
    '"lead":$_lead,"tasks":1,"terms":$_terms,"readback":{"id":"41","agreed":1795340080}'
    '${hardline == null ? '' : ',$hardline'}${receipt == null ? '' : ',"receipt":$receipt'}}';

const _readback = '{"kind":"message","id":"41","by":$_lead,"at":1795340070,"thread":"40","text":"I will put a link in."}';
const _held = '{"kind":"task","id":"44","by":$_lead,"at":1795340110,"title":"The cancel link","state":"blocked",'
    '"holder":$_codex,"hold":{"by":$_codex,"text":"May I force-push goal-40?"},"goal":"40"}';

AppState _state(List<String> entries) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(
      '{"type":"channel","channel":"nails","from":0,"entries":[${entries.join(',')}]}'))));
  return reduce(state, const ConnectionEvent(Connection.live));
}

Widget _screen(AppState state, {bool Function(String, HardLineAnswer)? onHardLine, String? focusTask}) => MaterialApp(
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(
        color: AtColors.bg,
        child: ChannelScreen(
          state: state,
          workspaceId: 'w17',
          focusTask: focusTask,
          onBack: () {},
          onOpenAgent: (_) {},
          onWatch: () {},
          onUnwatch: () {},
          onPost: (_, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) => true,
          onResume: (_) => true,
          onRetryPost: (_) {},
          onDeletePost: (_) {},
          onRetry: () {},
          pickFiles: () async => null,
          pickMedia: (_, _) async => null,
          onGoalMenu: (_) {},
          onHardLine: onHardLine,
        ),
      ),
    );

Future<void> _openGoal(WidgetTester tester) async {
  await tester.tap(find.bySemanticsLabel(RegExp(r'^goal 40,')));
  await tester.pumpAndSettle();
}

String _clock(int seconds) {
  final at = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
  return '${at.hour}:${at.minute.toString().padLeft(2, '0')}';
}

String _plainGoal(String hardline) =>
    '{"kind":"goal","id":"40","by":{"kind":"you"},"at":1795340060,"text":"Let customers cancel.","state":"blocked",'
    '"lead":$_lead,"tasks":1,$hardline}';

String _heldTask(String id, String question, {int at = 1795340110}) =>
    '{"kind":"task","id":"$id","by":$_lead,"at":$at,"title":"Task $id","state":"blocked",'
    '"holder":$_codex,"hold":{"by":$_codex,"text":"$question"},"goal":"40"}';

String _said(String id, int at, String text, String thread) =>
    '{"kind":"message","id":"$id","by":$_lead,"at":$at,"thread":"$thread","text":"$text"}';

void _narrowPhone(WidgetTester tester) {
  tester.view.physicalSize = const Size(360, 800);
  tester.view.devicePixelRatio = 1;
  tester.view.padding = const FakeViewPadding(top: 24, bottom: 24);
  tester.view.viewPadding = const FakeViewPadding(top: 24, bottom: 24);
  addTearDown(tester.view.reset);
}

List<String> _threeHeld({String text = 'Let customers cancel.'}) => [
      _goal(state: 'blocked', hardline: _asking).replaceFirst('Let customers cancel.', text),
      _readback,
      _held,
      _said('47', 1795340115, 'The cancel link is in. The reminder email sends it an hour before the booking.', '44'),
      _heldTask('45', "May I delete the old export folder? It holds last month's bookings, and the archive has been verified twice.", at: 1795340120),
      _said('48', 1795340125, 'Export cleanup is staged: eleven files, all of them older than the digest job.', '45'),
      _heldTask('46', 'May I merge the reminder branch onto main tonight? The tests pass and the deploy window closes at midnight.', at: 1795340130),
    ];

void main() {
  testWidgets('a parked question waits behind the resting line and asks nothing yet', (tester) async {
    phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state([_goal(hardline: _parked), _readback, _held])));
    await tester.pumpAndSettle();
    await _openGoal(tester);
    expect(find.text('Nothing needs you. Back at ${_clock(_back)}.'), findsOneWidget);
    expect(find.text('1 question waits for ${_clock(_back)}'), findsOneWidget);
    expect(find.text('Deny'), findsNothing);
    expect(find.text('Allow once'), findsNothing);
    expect(find.textContaining('May I force-push'), findsNothing, reason: 'the question is held for the check-back time');
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/channel-goal-question-parked.png'));
    semantics.dispose();
  });

  testWidgets('with no check-back time a parked question waits for when it is stuck', (tester) async {
    phone(tester);
    final goal = ChannelGoal.fromJson(jsonObject(_goal(hardline: '"hardline":{"task":"44","kind":"off-branch","words":"x","parked":true}')));
    expect(parkedLine(goal), "1 question waits for when it's stuck");
    expect(parkedLine(ChannelGoal.fromJson(jsonObject(_goal(hardline: _asking)))), isNull);
    expect(parkedLine(ChannelGoal.fromJson(jsonObject(_goal()))), isNull);
  });

  testWidgets('asked, the goal reads blocked and the question has Deny, Allow once and Widen', (tester) async {
    phone(tester);
    final semantics = tester.ensureSemantics();
    final answers = <(String, HardLineAnswer)>[];
    await tester.pumpWidget(_screen(
      _state([_goal(state: 'blocked', hardline: _asking), _readback, _held]),
      onHardLine: (task, answer) {
        answers.add((task, answer));
        return true;
      },
    ));
    await tester.pumpAndSettle();
    await _openGoal(tester);
    expect(find.text('May I force-push goal-40?'), findsOneWidget);
    expect(find.textContaining('outside access · held for ${_clock(_back)}'), findsOneWidget);
    expect(find.text('The other tasks are done.'), findsOneWidget);
    expect(find.text('Resume'), findsNothing, reason: 'a hard line has its own answers');
    expect(find.text('Widen access for #40'), findsOneWidget);
    expect(find.text('Force-push, for #40'), findsNothing, reason: 'the grant unfolds on a tap');
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/channel-goal-question-asks.png'));

    await tester.tap(find.text('Allow once'));
    await tester.pumpAndSettle();
    expect(answers, [('44', HardLineAnswer.allowOnce)]);
    await tester.tap(find.text('Deny'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(answers.length, 1, reason: 'one answer is sent once');
    semantics.dispose();
  });

  testWidgets('Widen unfolds one grant named for the refused line, and the grant answers', (tester) async {
    phone(tester);
    final answers = <(String, HardLineAnswer)>[];
    await tester.pumpWidget(_screen(
      _state([_goal(state: 'blocked', hardline: _asking), _readback, _held]),
      onHardLine: (task, answer) {
        answers.add((task, answer));
        return true;
      },
    ));
    await tester.pumpAndSettle();
    await _openGoal(tester);
    await tester.tap(find.text('Widen access for #40'));
    await tester.pumpAndSettle();
    expect(answers, isEmpty, reason: 'opening Widen answers nothing');
    expect(find.text('Force-push, for #40'), findsOneWidget);
    expect(find.text('until #40 closes'), findsOneWidget);
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/channel-goal-question-widen.png'));
    await tester.tap(find.text('Force-push, for #40'));
    await tester.pumpAndSettle();
    expect(answers, [('44', HardLineAnswer.widen)]);
  });

  group('a notification tap on a goal lands in the goal thread', () {
    double top(WidgetTester tester, Finder found) => tester.getTopLeft(found).dy;
    double foot(WidgetTester tester) => tester.view.physicalSize.height / tester.view.devicePixelRatio;

    testWidgets("the goal's own id opens its thread on the hard-line question", (tester) async {
      phone(tester);
      final entries = [
        _goal(state: 'blocked', hardline: _asking),
        _readback,
        _held,
        for (var i = 0; i < 120; i++) _said('m$i', 1795340200 + i, 'later line $i', '40'),
      ];
      await tester.pumpWidget(_screen(_state(entries), focusTask: '40'));
      await tester.pumpAndSettle();
      final ask = find.text('May I force-push goal-40?');
      expect(ask, findsOneWidget, reason: 'the question draws only inside the goal thread');
      expect(find.text('Allow once'), findsOneWidget);
      expect(top(tester, ask), inInclusiveRange(0, foot(tester)));
      expect(find.text('later line 119').hitTestable(), findsNothing, reason: 'it opens on the question, not the end');
    });

    testWidgets("the lead's own hard line on the goal opens its thread on it", (tester) async {
      phone(tester);
      const own = '"hardline":{"task":"40","kind":"merge-to-main","words":"May I merge goal-40 into main?"}';
      await tester.pumpWidget(_screen(_state([_goal(state: 'blocked', hardline: own), _readback]), focusTask: '40'));
      await tester.pumpAndSettle();
      expect(find.text('May I merge goal-40 into main?').hitTestable(), findsOneWidget);
      expect(find.text('Allow once'), findsOneWidget);
    });

    testWidgets("a task in the goal opens the thread at that task's hold, far above the end", (tester) async {
      phone(tester);
      final entries = [
        _goal(state: 'working'),
        _readback,
        _held,
        for (var i = 0; i < 120; i++) _said('m$i', 1795340200 + i, 'later line $i', '40'),
      ];
      await tester.pumpWidget(_screen(_state(entries), focusTask: '44'));
      await tester.pumpAndSettle();
      final hold = find.text('May I force-push goal-40?');
      expect(hold, findsOneWidget, reason: "a goal's task holds draw only inside the goal thread");
      expect(top(tester, hold), inInclusiveRange(0, foot(tester)));
      expect(find.text('later line 119').hitTestable(), findsNothing);
    });

    testWidgets('a goal that came with the log after the screen opened is still opened on', (tester) async {
      phone(tester);
      final entries = [_goal(state: 'blocked', hardline: _asking), _readback, _held];
      await tester.pumpWidget(_screen(_state(const []), focusTask: '40'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(_screen(_state(entries), focusTask: '40'));
      await tester.pumpAndSettle();
      expect(find.text('May I force-push goal-40?').hitTestable(), findsOneWidget);
    });

    testWidgets("a task whose goal is not in the loaded page keeps the channel's log", (tester) async {
      phone(tester);
      await tester.pumpWidget(_screen(_state([_readback, _held]), focusTask: '44'));
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel(RegExp(r'^goal 40,')), findsNothing);
      expect(find.text('Let customers cancel.'), findsNothing);
    });

    testWidgets('a plain channel task stays in the channel log, scrolled to its hold', (tester) async {
      phone(tester);
      const plain = '{"kind":"task","id":"6","by":$_lead,"at":1795340300,"title":"Migrate","state":"blocked",'
          '"holder":$_codex,"hold":{"by":$_codex,"text":"Run the migration?"}}';
      final entries = [
        _goal(state: 'blocked', hardline: _asking),
        _readback,
        _held,
        plain,
        for (var i = 0; i < 120; i++) _said('m$i', 1795340400 + i, 'later line $i', '6'),
      ];
      await tester.pumpWidget(_screen(_state(entries), focusTask: '6'));
      await tester.pumpAndSettle();
      final hold = find.text('Run the migration?');
      expect(hold, findsOneWidget);
      expect(top(tester, hold), inInclusiveRange(0, foot(tester)));
      expect(find.text('May I force-push goal-40?'), findsNothing, reason: "still the channel: the goal's question is in its thread");
    });
  });

  test("Widen's grant reads as the line it lifts, and off the branch as going full", () {
    expect(widenGrant('merge-to-main', '9'), (title: 'Merge to main, for #9', detail: 'until #9 closes'));
    expect(widenGrant('production-or-secrets', '9').title, 'Production or secrets, for #9');
    final off = widenGrant('off-branch', '9');
    expect(off.title, 'Full, short of the hard lines, for #9');
    expect(off.detail, startsWith('stops only at force-push'));
  });

  testWidgets("a lead stopped at a hard line itself asks on the goal, with the same answers", (tester) async {
    phone(tester);
    final answers = <(String, HardLineAnswer)>[];
    const own = '"hardline":{"task":"40","kind":"merge-to-main","words":"May I merge goal-40 into main?"}';
    await tester.pumpWidget(_screen(
      _state([_goal(state: 'blocked', hardline: own), _readback]),
      onHardLine: (task, answer) {
        answers.add((task, answer));
        return true;
      },
    ));
    await tester.pumpAndSettle();
    await _openGoal(tester);
    expect(find.text('May I merge goal-40 into main?'), findsOneWidget);
    expect(find.text('Widen access for #40'), findsOneWidget);
    await tester.tap(find.text('Allow once'));
    await tester.pumpAndSettle();
    expect(answers, [('40', HardLineAnswer.allowOnce)], reason: "the lead's task is the goal");
  });

  testWidgets('Deny answers with the deny answer', (tester) async {
    phone(tester);
    final answers = <(String, HardLineAnswer)>[];
    await tester.pumpWidget(_screen(
      _state([_goal(state: 'blocked', hardline: _asking), _readback, _held]),
      onHardLine: (task, answer) {
        answers.add((task, answer));
        return true;
      },
    ));
    await tester.pumpAndSettle();
    await _openGoal(tester);
    await tester.tap(find.text('Deny'));
    await tester.pumpAndSettle();
    expect(answers, [('44', HardLineAnswer.deny)]);
  });

  testWidgets('a question the link cannot carry stays unanswerable, and can be answered once it can', (tester) async {
    phone(tester);
    var live = false;
    final answers = <HardLineAnswer>[];
    await tester.pumpWidget(_screen(
      _state([_goal(state: 'blocked', hardline: _asking), _readback, _held]),
      onHardLine: (task, answer) {
        if (!live) return false;
        answers.add(answer);
        return true;
      },
    ));
    await tester.pumpAndSettle();
    await _openGoal(tester);
    live = true;
    await tester.tap(find.text('Allow once'));
    await tester.pumpAndSettle();
    expect(answers, [HardLineAnswer.allowOnce]);
  });

  testWidgets('the receipt names the hard lines the grants show it went past', (tester) async {
    phone(tester);
    const past = '{"pr":{"number":212,"url":"https://forge/acme/nails/pulls/212","state":"open"},"tests":"passed","past":["force-push","delete-data"]}';
    await tester.pumpWidget(_screen(_state([_goal(state: 'done', receipt: past), _readback])));
    await tester.pumpAndSettle();
    await _openGoal(tester);
    expect(find.text('Nothing past a hard line without you'), findsOneWidget);
    expect(find.text('you allowed force-push · delete-data'), findsOneWidget);
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/channel-goal-receipt-past.png'));
  });

  test('a receipt with no hard line past draws no such check until the host can vouch for one', () {
    final goal = ChannelGoal.fromJson(jsonObject(_goal(state: 'done', receipt: '{"tests":"passed"}')));
    expect(receiptChecks(goal).map((check) => check.line), ['Tests pass']);
  });

  test('the question, its answers and the receipt read and write as the host words them', () {
    final goal = ChannelGoal.fromJson(jsonObject(_goal(hardline: _parked, receipt: '{"past":["force-push"]}')));
    expect(goal.hardline?.task, '44');
    expect((goal.hardline?.kind, goal.hardline?.parked, goal.hardline?.until), ('force-push', true, _back));
    expect(goal.receipt?.past, ['force-push']);
    expect(ChannelGoal.fromJson(goal.toJson()).hardline?.words, 'May I force-push goal-40?');
    for (final (answer, wire) in [
      (HardLineAnswer.deny, 'deny'),
      (HardLineAnswer.allowOnce, 'allow_once'),
      (HardLineAnswer.widen, 'widen'),
    ]) {
      final post = PostMsg(request: 1, channel: 'nails', text: '', thread: '44', hardline: answer).toJson();
      expect(post['hardline'], wire);
      expect(HardLineAnswer.fromJson(wire), answer);
    }
    expect(const PostMsg(request: 1, channel: 'nails', text: 'x').toJson().containsKey('hardline'), isFalse);
  });

  testWidgets('with three held tasks the question is still drawn, and answers', (tester) async {
    _narrowPhone(tester);
    final semantics = tester.ensureSemantics();
    final answers = <(String, HardLineAnswer)>[];
    await tester.pumpWidget(_screen(
      _state(_threeHeld()),
      onHardLine: (task, answer) {
        answers.add((task, answer));
        return true;
      },
    ));
    await tester.pumpAndSettle();
    await _openGoal(tester);
    expect(find.byType(HardLineQuestion), findsOneWidget, reason: 'a lazy log built the rows under it and never the card');
    await tester.tap(find.text('Allow once'));
    await tester.pumpAndSettle();
    expect(answers, [('44', HardLineAnswer.allowOnce)]);
    semantics.dispose();
  });

  testWidgets('a long goal text still leaves the question reachable', (tester) async {
    _narrowPhone(tester);
    final semantics = tester.ensureSemantics();
    final long = List.filled(60, 'Let customers cancel a booking from the reminder email.').join(' ');
    final answers = <(String, HardLineAnswer)>[];
    await tester.pumpWidget(_screen(
      _state(_threeHeld(text: long)),
      onHardLine: (task, answer) {
        answers.add((task, answer));
        return true;
      },
    ));
    await tester.pumpAndSettle();
    await _openGoal(tester);
    final card = find.byType(HardLineQuestion);
    if (card.evaluate().isEmpty) {
      await tester.dragUntilVisible(card, find.byType(LazyLog), const Offset(0, 200));
    }
    expect(card, findsOneWidget);
    await tester.tap(find.text('Deny'));
    await tester.pumpAndSettle();
    expect(answers, [('44', HardLineAnswer.deny)]);
    semantics.dispose();
  });

  group('the question stands where it was asked', () {
    const earlier = 'The cancel link is in.';
    const later = 'The reminder email sends it an hour before the booking.';
    const question = 'May I force-push goal-40?';
    const you = '{"kind":"you"}';

    String said(String id, int at, String text, {required bool yours}) =>
        '{"kind":"message","id":"$id","by":${yours ? you : _lead},"at":$at,"thread":"40","text":"$text"}';

    // A resting goal keeps only your messages in the log, the rest behind
    // `details` (decision BY); a goal sent before terms draws every message.
    List<String> log({required String hardline, bool lead = false, bool resting = true}) => [
          resting ? _goal(state: 'blocked', hardline: hardline) : _plainGoal(hardline),
          if (resting) _readback,
          if (!lead) _held,
          said('47', 1795340150, earlier, yours: resting),
          said('48', 1795340160, later, yours: resting),
        ];

    Future<double> top(WidgetTester tester, String text) async =>
        tester.getTopLeft(find.textContaining(text, findRichText: true)).dy;

    Future<void> open(WidgetTester tester, List<String> entries) async {
      phone(tester);
      await tester.pumpWidget(_screen(_state(entries), onHardLine: (_, _) => true));
      await tester.pumpAndSettle();
      await _openGoal(tester);
    }

    for (final resting in [true, false]) {
      final goal = resting ? 'a resting goal' : 'a goal with no terms';

      testWidgets("$goal: a member task's question asked after the messages draws below them", (tester) async {
        await open(tester, log(hardline: '"hardline":{"task":"44","kind":"force-push","words":"$question","at":1795340200}', resting: resting));
        expect(find.byType(HardLineQuestion), findsOneWidget);
        expect(await top(tester, question), greaterThan(await top(tester, later)));
        expect(await top(tester, later), greaterThan(await top(tester, earlier)));
      });

      testWidgets('$goal: a question asked between two messages draws between them', (tester) async {
        await open(tester, log(hardline: '"hardline":{"task":"44","kind":"force-push","words":"$question","at":1795340155}', resting: resting));
        expect(await top(tester, question), greaterThan(await top(tester, earlier)));
        expect(await top(tester, question), lessThan(await top(tester, later)));
      });

      testWidgets("$goal: the lead's own question asked after the messages draws below them", (tester) async {
        const own = '"hardline":{"task":"40","kind":"merge-to-main","words":"May I merge goal-40 into main?","at":1795340200}';
        await open(tester, log(hardline: own, lead: true, resting: resting));
        expect(find.byType(HardLineQuestion), findsOneWidget);
        expect(await top(tester, 'May I merge goal-40'), greaterThan(await top(tester, later)));
      });

      testWidgets("$goal: a member task's question with no time keeps its task line's place", (tester) async {
        await open(tester, log(hardline: '"hardline":{"task":"44","kind":"force-push","words":"$question"}', resting: resting));
        expect(await top(tester, question), lessThan(await top(tester, earlier)));
      });

      testWidgets("$goal: the lead's own question with no time keeps its place under the goal", (tester) async {
        const own = '"hardline":{"task":"40","kind":"merge-to-main","words":"May I merge goal-40 into main?"}';
        await open(tester, log(hardline: own, lead: true, resting: resting));
        expect(await top(tester, 'May I merge goal-40'), lessThan(await top(tester, earlier)));
      });
    }

    test('the time the host stamps reads, and an old host that sends none reads 0', () {
      final stamped = HardLineAsk.fromJson(jsonObject('{"task":"44","kind":"force-push","words":"x","at":1795340200}'));
      expect(stamped.at, 1795340200);
      expect(HardLineAsk.fromJson(stamped.toJson().cast<String, Object?>()).at, 1795340200);
      final old = HardLineAsk.fromJson(jsonObject('{"task":"44","kind":"force-push","words":"x"}'));
      expect(old.at, 0);
      expect(old.toJson().containsKey('at'), isFalse);
    });
  });
}
