import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/goal_calm.dart';
import 'package:agent_terminal/screens/goal_view.dart';
import 'package:agent_terminal/screens/question_block.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/goal_conversation.dart';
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

String _goal({String state = 'working', String? hardline, String? receipt, bool held = false}) =>
    '{"kind":"goal","id":"40","by":{"kind":"you"},"at":1795340060,"text":"Let customers cancel.","state":"$state",'
    '"lead":$_lead,"tasks":1,"terms":$_terms,"readback":{"id":"41","agreed":1795340080}'
    '${held ? ',"hold":{"by":$_lead,"text":"May I merge goal-40 into main?"}' : ''}'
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

typedef _Answer = (String, HardLineAnswer);

Widget _view(AppState state, {bool Function(String, HardLineAnswer)? onAnswer}) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(
        color: AtColors.bg,
        child: GoalScreen(
          state: state,
          workspaceId: 'w17',
          goalId: '40',
          onBack: () {},
          onOpenAgent: (_) {},
          onOpenTerminal: (_) {},
          onWatch: (_) {},
          onUnwatch: (_) {},
          onPost: (_, _, {required thread, mentions = const [], media = const [], resume = false, agrees, hardline}) =>
              hardline == null || (onAnswer?.call(thread, hardline) ?? true),
          onResume: (_, _) => true,
          onRetryPost: (_) {},
          onDeletePost: (_) {},
          onRetry: () {},
          pickFiles: () async => null,
          pickMedia: (_, _) async => null,
        ),
      ),
    );

Future<void> _open(WidgetTester tester, List<String> entries, {bool Function(String, HardLineAnswer)? onAnswer}) async {
  phone(tester);
  await tester.pumpWidget(_view(_state(entries), onAnswer: onAnswer));
  await tester.pumpAndSettle();
}

bool Function(String, HardLineAnswer) _into(List<_Answer> answers) => (task, answer) {
      answers.add((task, answer));
      return true;
    };

String _clock(int seconds) {
  final at = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
  return '${at.hour}:${at.minute.toString().padLeft(2, '0')}';
}

String _said(String id, int at, String text, String thread) =>
    '{"kind":"message","id":"$id","by":$_lead,"at":$at,"thread":"$thread","text":"$text"}';

const _own = '"hardline":{"task":"40","kind":"merge-to-main","words":"May I merge goal-40 into main?"}';

void main() {
  group('a hard line in the goal view', () {
    testWidgets('a parked question waits behind the resting line and asks nothing yet', (tester) async {
      await _open(tester, [_goal(hardline: _parked), _readback, _held]);

      expect(find.text('Nothing needs you. Back at ${_clock(_back)}.'), findsOneWidget);
      expect(find.text('1 question waits for ${_clock(_back)}'), findsOneWidget);
      expect(find.byType(QuestionBlock), findsNothing);
      expect(find.textContaining('May I force-push'), findsNothing, reason: 'the question is held for the check-back time');
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/goal-question-parked.png'));
    });

    testWidgets('asked, the goal reads needs you and the question has Deny, Allow and Widen', (tester) async {
      final answers = <_Answer>[];
      await _open(tester, [_goal(state: 'blocked', hardline: _asking), _readback, _held], onAnswer: _into(answers));

      expect(find.text('May I force-push goal-40?'), findsOneWidget);
      expect(find.textContaining('held for ${_clock(_back)}'), findsOneWidget);
      expect(find.text('The other tasks are done.'), findsOneWidget);
      expect(find.text('Resume'), findsNothing, reason: 'a hard line has its own answers');
      expect(find.text('Force-push, for #40'), findsNothing, reason: 'the grant unfolds on a tap');
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/goal-question-asks.png'));

      await tester.tap(find.text('Allow'));
      await tester.pumpAndSettle();
      expect(answers, [('44', HardLineAnswer.allowOnce)]);
    });

    testWidgets('Widen unfolds one grant named for the refused line, and the grant answers', (tester) async {
      final answers = <_Answer>[];
      await _open(tester, [_goal(state: 'blocked', hardline: _asking), _readback, _held], onAnswer: _into(answers));

      await tester.tap(find.text('Widen access for #40'));
      await tester.pumpAndSettle();
      expect(answers, isEmpty, reason: 'opening Widen answers nothing');
      expect(find.text('until #40 closes'), findsOneWidget);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/goal-question-widen.png'));
      await tester.tap(find.text('Force-push, for #40'));
      await tester.pumpAndSettle();
      expect(answers, [('44', HardLineAnswer.widen)]);
    });

    testWidgets("a lead stopped at a hard line itself asks on the goal, and Deny answers it", (tester) async {
      final answers = <_Answer>[];
      await _open(tester, [_goal(state: 'blocked', hardline: _own, held: true), _readback], onAnswer: _into(answers));

      expect(find.text('May I merge goal-40 into main?'), findsOneWidget);
      await tester.tap(find.text('Deny'));
      await tester.pumpAndSettle();
      expect(answers, [('40', HardLineAnswer.deny)], reason: "the lead's task is the goal");
    });

    testWidgets('a question the link cannot carry stays, and can be answered once it can', (tester) async {
      var live = false;
      final answers = <HardLineAnswer>[];
      await _open(tester, [_goal(state: 'blocked', hardline: _asking), _readback, _held], onAnswer: (_, answer) {
        if (!live) return false;
        answers.add(answer);
        return true;
      });

      await tester.tap(find.text('Allow'));
      await tester.pumpAndSettle();
      live = true;
      await tester.tap(find.text('Allow'));
      await tester.pumpAndSettle();
      expect(answers, [HardLineAnswer.allowOnce]);
    });

    testWidgets('the receipt names the hard lines the grants show it went past', (tester) async {
      const past = '{"pr":{"number":212,"url":"https://forge/acme/nails/pulls/212","state":"open"},"tests":"passed","past":["force-push","delete-data"]}';
      await _open(tester, [_goal(state: 'done', receipt: past), _readback]);

      expect(find.text('Nothing past a hard line without you'), findsOneWidget);
      expect(find.text('you allowed force-push · delete-data'), findsOneWidget);
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/goal-receipt-past.png'));
    });
  });

  test('the conversation says where a question was asked, by its hold time', () {
    List<String> order(String hold) {
      final entries = [
        _goal(state: 'blocked', hardline: _asking),
        _said('47', 1795340150, 'earlier', '40'),
        _said('48', 1795340160, 'later', '40'),
        '{"kind":"task","id":"44","by":$_lead,"at":1795340110,"title":"The cancel link","state":"blocked",'
            '"holder":$_codex,"hold":{"by":$_codex,"text":"May I force-push goal-40?"$hold},"goal":"40"}',
      ].map((line) => ChannelEntry.fromJson(jsonObject(line))).toList();
      final items = goalConversation(entries.first as ChannelGoal, entries.sublist(1), waiting: {'44'});
      return [
        for (final item in items)
          switch (item) {
            GoalRun(:final messages) => messages.map((m) => m.text).join(' '),
            GoalAsked() => 'asked',
            _ => 'you',
          },
      ];
    }

    expect(order(',"at":1795340200'), ['you', 'earlier later', 'asked']);
    expect(order(',"at":1795340155'), ['you', 'earlier', 'asked', 'later']);
    expect(order(''), ['you', 'asked', 'earlier later'], reason: "an old host sends no time: the task line's place");
  });

  test('with no check-back time a parked question waits for when it is stuck', () {
    final goal = ChannelGoal.fromJson(jsonObject(_goal(hardline: '"hardline":{"task":"44","kind":"off-branch","words":"x","parked":true}')));
    expect(parkedLine(goal), "1 question waits for when it's stuck");
    expect(parkedLine(ChannelGoal.fromJson(jsonObject(_goal(hardline: _asking)))), isNull);
    expect(parkedLine(ChannelGoal.fromJson(jsonObject(_goal()))), isNull);
  });

  test("Widen's grant reads as the line it lifts, and off the branch as going full", () {
    expect(widenGrant('merge-to-main', '9'), (title: 'Merge to main, for #9', detail: 'until #9 closes'));
    expect(widenGrant('production-or-secrets', '9').title, 'Production or secrets, for #9');
    final off = widenGrant('off-branch', '9');
    expect(off.title, 'Full, short of the hard lines, for #9');
    expect(off.detail, startsWith('stops only at force-push'));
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

  test('the time the host stamps reads, and an old host that sends none reads 0', () {
    final stamped = HardLineAsk.fromJson(jsonObject('{"task":"44","kind":"force-push","words":"x","at":1795340200}'));
    expect(stamped.at, 1795340200);
    expect(HardLineAsk.fromJson(stamped.toJson().cast<String, Object?>()).at, 1795340200);
    final old = HardLineAsk.fromJson(jsonObject('{"task":"44","kind":"force-push","words":"x"}'));
    expect(old.at, 0);
    expect(old.toJson().containsKey('at'), isFalse);
  });
}
