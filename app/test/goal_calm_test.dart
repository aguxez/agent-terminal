import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/goal_calm.dart';
import 'package:agent_terminal/screens/goal_view.dart';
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
const _terms = '{"done":"pr","access":"branch","back":1795344720,"ask":"at_back"}';
const _text = 'Let customers cancel a booking from the reminder email.';

String _goal({String state = 'working', String? readback, bool stalled = false, String? receipt, String? result}) =>
    '{"kind":"goal","id":"40","by":{"kind":"you"},"at":1795340060,"text":"$_text","state":"$state",'
    '"lead":$_lead,"tasks":1,"terms":$_terms'
    '${readback == null ? '' : ',"readback":$readback'}${stalled ? ',"stalled":true' : ''}'
    '${receipt == null ? '' : ',"receipt":$receipt'}${result == null ? '' : ',"result":"$result"'}}';

String _said(String id, int at, String text) =>
    '{"kind":"message","id":"$id","by":$_lead,"at":$at,"thread":"40","text":"$text"}';

const _readback = "I'll put a signed cancel link in the reminder email. Done is a PR for your review, not merged.";
final _thread = [
  _said('41', 1795340070, _readback),
  _said('43', 1795340100, 'Plan: three tasks, codex 01 takes the link.'),
  '{"kind":"task","id":"44","by":$_lead,"at":1795340110,"title":"The cancel link","state":"working",'
      '"holder":{"kind":"agent","pane":"w17:pZ1","profile":"codex"},"goal":"40"}',
];

AppState _state(List<String> entries) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(
      '{"type":"channel","channel":"nails","from":0,"entries":[${entries.join(',')}]}'))));
  return reduce(state, const ConnectionEvent(Connection.live));
}

typedef _Posted = ({String text, String thread, String? agrees});

Widget _view(AppState state, {List<_Posted>? posted, void Function(Pane)? onOpenTerminal}) => MaterialApp(
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(
        color: AtColors.bg,
        child: GoalScreen(
          state: state,
          workspaceId: 'w17',
          goalId: '40',
          onBack: () {},
          onOpenAgent: (_) {},
          onOpenTerminal: onOpenTerminal ?? (_) {},
          onWatch: (_) {},
          onUnwatch: (_) {},
          onPost: (_, text, {required thread, mentions = const [], media = const [], resume = false, agrees, hardline}) {
            posted?.add((text: text, thread: thread, agrees: agrees));
            return true;
          },
          onResume: (_, _) => true,
          onRetryPost: (_) {},
          onDeletePost: (_) {},
          onRetry: () {},
          pickFiles: () async => null,
          pickMedia: (_, _) async => null,
        ),
      ),
    );

Future<void> _mount(WidgetTester tester, Widget screen) async {
  phone(tester);
  await tester.pumpWidget(screen);
  await tester.pumpAndSettle();
}

String _clock(int seconds) {
  final at = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
  return '${at.hour}:${at.minute.toString().padLeft(2, '0')}';
}

void main() {
  testWidgets('the read-back waits for Looks right, which names it', (tester) async {
    final posted = <_Posted>[];
    await _mount(tester, _view(_state([_goal(readback: '{"id":"41"}'), ..._thread]), posted: posted));

    expect(find.textContaining('signed cancel link'), findsOneWidget);
    expect(find.text('Change'), findsOneWidget);
    expect(find.textContaining('Nothing needs you'), findsNothing, reason: 'it does not rest before you agree');
    await tester.tap(find.text('Looks right'));
    await tester.pumpAndSettle();
    expect(posted, [(text: 'Looks right', thread: '40', agrees: '41')]);
  });

  testWidgets('Change puts you in the box to say what is off', (tester) async {
    await _mount(tester, _view(_state([_goal(readback: '{"id":"41"}'), ..._thread])));

    await tester.tap(find.text('Change'));
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus, isTrue);
  });

  testWidgets('agreed, the goal rests on one line and keeps the rest behind details', (tester) async {
    await _mount(tester, _view(_state([_goal(readback: '{"id":"41","agreed":1795340080}'), ..._thread])));

    expect(find.text('Nothing needs you. Back at ${_clock(1795344720)}.'), findsOneWidget);
    expect(find.textContaining('Plan: three tasks', findRichText: true), findsNothing);
    expect(find.text('Looks right'), findsNothing);
    expect(find.text('PR for my review · on the branch · back ${_clock(1795344720)} · asks at ${_clock(1795344720)}'),
        findsOneWidget, reason: 'the head carries the terms');

    await tester.tap(find.bySemanticsLabel('details'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Plan: three tasks', findRichText: true), findsOneWidget);
    expect(find.textContaining('signed cancel link', findRichText: true), findsNothing, reason: 'the read-back is folded to its line');
    await tester.tap(find.bySemanticsLabel(RegExp(r'^agreed ')));
    await tester.pumpAndSettle();
    expect(find.textContaining('signed cancel link', findRichText: true), findsOneWidget);
  });

  testWidgets('stalled: said in the goal, with the way to the terminal', (tester) async {
    final state = _state([_goal(readback: '{"id":"41","agreed":1795340080}', stalled: true), ..._thread]);
    Pane? opened;
    await _mount(tester, _view(state, onOpenTerminal: (pane) => opened = pane));
    expect(find.text('stalled · lead hermes 01'), findsOneWidget);
    expect(find.text('hermes 01 stopped without finishing.'), findsOneWidget);
    await tester.tap(find.text('Open the terminal'));
    expect(opened?.id, 'w17:p3G');
  });

  testWidgets('the receipt: the outcome, then only the checks the host found', (tester) async {
    const receipt = '{"pr":{"number":212,"url":"https://forge/acme/nails/pulls/212","state":"merged"},'
        '"tests":"passed","diff":{"files":6,"added":184,"removed":21},"commit":"9f2c1aa0b1"}';
    await _mount(tester, _view(_state([
      _goal(state: 'done', readback: '{"id":"41","agreed":1795340080}', receipt: receipt, result: 'done'),
      ..._thread,
    ])));

    expect(find.text('PR #212 is merged.'), findsOneWidget);
    expect(find.text('Merged into main'), findsOneWidget);
    expect(find.text('9f2c1aa · 6 files · +184 −21'), findsOneWidget);
    expect(find.text('Tests pass'), findsOneWidget);
    expect(find.text('Open PR #212'), findsOneWidget);
  });

  test('a check the host could not find is left out', () {
    final goal = ChannelGoal.fromJson(jsonObject(_goal(
      state: 'done',
      readback: '{"id":"41","agreed":1}',
      receipt: '{"diff":{"files":1,"added":2,"removed":0}}',
      result: 'customers can cancel',
    )));
    expect(receiptOutcome(goal), 'customers can cancel');
    expect(receiptChecks(goal), [(line: 'Not merged', fact: '1 file · +2 −0')]);
  });

  testWidgets('a done goal without a receipt keeps its conversation', (tester) async {
    await _mount(tester, _view(_state([
      _goal(state: 'done', readback: '{"id":"41","agreed":1795340080}', result: 'done'),
      ..._thread,
    ])));

    expect(find.byType(ReceiptCard), findsNothing);
    expect(find.textContaining('Plan: three tasks', findRichText: true), findsOneWidget);
  });

  group('drawn before the host says so', () {
    test('Looks right reads agreed at once, until the goal itself does', () {
      var state = _state([_goal(readback: '{"id":"41"}'), ..._thread]);
      state = postSent(
        state,
        const PendingPost(request: 3, channel: 'nails', text: 'Looks right', thread: '40', agrees: ReadBack(id: '41', agreed: 9)),
      );
      ChannelGoal goal(AppState state) => state.channels['nails']!.entries.whereType<ChannelGoal>().single;
      expect(goal(viewOf(state)).readback?.agreed, 9);
      state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject('{"type":"posted","request":3,"id":"45"}'))));
      final reply = '{"kind":"message","id":"45","by":{"kind":"you"},"at":1795340090,"thread":"40","text":"Looks right"}';
      state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(
          '{"type":"channel","channel":"nails","from":0,"entries":[${[_goal(readback: '{"id":"41"}'), ..._thread, reply].join(',')}]}'))));
      expect(goal(viewOf(state)).readback?.agreed, 9, reason: 'the reply landed, the goal is not agreed yet');
      state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(
          '{"type":"channel","channel":"nails","from":0,"entries":[${[_goal(readback: '{"id":"41","agreed":12}'), ..._thread, reply].join(',')}]}'))));
      expect(state.posts, isEmpty);
      expect(goal(viewOf(state)).readback?.agreed, 12);
    });

    test('closing a goal keeps its terms and read-back', () {
      var state = _state([_goal(readback: '{"id":"41","agreed":1}'), ..._thread]);
      state = closeGoalSent(state, const GoalClose(request: 4, channel: 'nails', goal: '40'));
      final goal = viewOf(state).channels['nails']!.entries.whereType<ChannelGoal>().single;
      expect(goal.state, TaskState.canceled);
      expect(goal.terms?.access, Access.branch);
      expect(goal.readback?.id, '41');
    });
  });
}
