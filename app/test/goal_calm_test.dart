import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/channel.dart';
import 'package:agent_terminal/screens/goal_calm.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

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

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget _screen(AppState state, {ChannelPost? onPost, void Function(Pane)? onOpenAgent}) => MaterialApp(
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(
        color: AtColors.bg,
        child: ChannelScreen(
          state: state,
          workspaceId: 'w17',
          onBack: () {},
          onOpenAgent: onOpenAgent ?? (_) {},
          onWatch: () {},
          onUnwatch: () {},
          onPost: onPost ?? (_, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) => true,
          onResume: (_) => true,
          onRetryPost: (_) {},
          onDeletePost: (_) {},
          onRetry: () {},
          pickFiles: () async => null,
          pickMedia: (_, _) async => null,
          onGoalMenu: (_) {},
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

void main() {
  testWidgets('the read-back waits for Looks right, which names it', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final posted = <({String text, String? thread, String? agrees})>[];
    await tester.pumpWidget(_screen(
      _state([_goal(readback: '{"id":"41"}'), ..._thread]),
      onPost: (text, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) {
        posted.add((text: text, thread: thread, agrees: agrees));
        return true;
      },
    ));
    await tester.pumpAndSettle();
    await _openGoal(tester);
    expect(find.textContaining('signed cancel link'), findsOneWidget);
    expect(find.text('Change'), findsOneWidget);
    expect(find.textContaining('Nothing needs you'), findsNothing, reason: 'it does not rest before you agree');
    await tester.tap(find.text('Looks right'));
    await tester.pumpAndSettle();
    expect(posted, [(text: 'Looks right', thread: '40', agrees: '41')]);
    semantics.dispose();
  });

  testWidgets('Change puts you in the box to say what is off', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state([_goal(readback: '{"id":"41"}'), ..._thread])));
    await tester.pumpAndSettle();
    await _openGoal(tester);
    await tester.tap(find.text('Change'));
    await tester.pumpAndSettle();
    final box = tester.widget<EditableText>(find.byType(EditableText));
    expect(box.focusNode.hasFocus, isTrue);
    semantics.dispose();
  });

  testWidgets('agreed, the thread rests on one line and keeps the rest behind details', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state([_goal(readback: '{"id":"41","agreed":1795340080}'), ..._thread])));
    await tester.pumpAndSettle();
    await _openGoal(tester);
    expect(find.text('Nothing needs you. Back at ${_clock(1795344720)}.'), findsOneWidget);
    expect(find.textContaining('Plan: three tasks'), findsNothing);
    expect(find.text('Looks right'), findsNothing);
    // Decision CC: the head rests folded; tap unfolds the terms and state line.
    expect(find.text('PR for my review · on the branch · back ${_clock(1795344720)} · asks at ${_clock(1795344720)}'),
        findsNothing);
    await tester.tap(find.text(_text));
    await tester.pumpAndSettle();
    expect(find.text('PR for my review · on the branch · back ${_clock(1795344720)} · asks at ${_clock(1795344720)}'),
        findsOneWidget, reason: 'the unfolded head carries the terms');

    await tester.tap(find.bySemanticsLabel('details'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Plan: three tasks'), findsOneWidget);
    expect(find.textContaining('signed cancel link'), findsNothing, reason: 'the read-back is folded to its line');
    await tester.tap(find.bySemanticsLabel(RegExp(r'^agreed ')));
    await tester.pumpAndSettle();
    expect(find.textContaining('signed cancel link'), findsOneWidget);
    semantics.dispose();
  });

  String task(String state, {String goal = '40'}) =>
      '{"kind":"task","id":"44","by":$_lead,"at":1795340110,"title":"The cancel link","state":"$state",'
      '"holder":{"kind":"agent","pane":"w17:pZ1","profile":"codex"},"goal":"$goal"}';
  const agreed = '{"id":"41","agreed":1795340080}';
  final leadAlone = RegExp(r'^Members\nhermes 01, lead, working$');
  final lead = RegExp(r'^hermes 01, lead, working$');
  final withWorker = RegExp(r'^codex 01, working$');

  testWidgets('a calm goal whose task a worker holds shows the worker in the strip', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state([_goal(readback: agreed), _thread[0], _thread[1], task('working')])));
    await tester.pumpAndSettle();
    await _openGoal(tester);
    expect(find.bySemanticsLabel(lead), findsOneWidget);
    expect(find.bySemanticsLabel(withWorker), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('a worker whose task in the goal is done leaves the strip', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state([_goal(readback: agreed), _thread[0], _thread[1], task('done')])));
    await tester.pumpAndSettle();
    await _openGoal(tester);
    expect(find.bySemanticsLabel(withWorker), findsNothing);
    expect(find.bySemanticsLabel(leadAlone), findsOneWidget);
    semantics.dispose();
  });

  testWidgets("another goal's worker is not in the strip", (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state([_goal(readback: agreed), _thread[0], _thread[1], task('working', goal: '99')])));
    await tester.pumpAndSettle();
    await _openGoal(tester);
    expect(find.bySemanticsLabel(withWorker), findsNothing);
    expect(find.bySemanticsLabel(leadAlone), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('stalled: on the channel line, in the head, and the way to the terminal', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    Pane? opened;
    await tester.pumpWidget(_screen(
      _state([_goal(readback: '{"id":"41","agreed":1795340080}', stalled: true), ..._thread]),
      onOpenAgent: (pane) => opened = pane,
    ));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(RegExp(r'^goal 40, .*stalled')), findsOneWidget);
    expect(find.textContaining('stopped without finishing'), findsOneWidget);
    await _openGoal(tester);
    expect(find.text('hermes 01 stopped without finishing.'), findsOneWidget);
    // Decision CC: the folded head announces stalled; tapping unfolds the state line.
    expect(find.bySemanticsLabel(RegExp(r'stalled · ')), findsOneWidget);
    await tester.tap(find.bySemanticsLabel(RegExp(r'stalled · ')));
    await tester.pumpAndSettle();
    expect(find.textContaining('stalled · '), findsOneWidget);
    await tester.tap(find.text('Open the terminal'));
    expect(opened?.id, 'w17:p3G');
    semantics.dispose();
  });

  testWidgets('the receipt: the outcome, then only the checks the host found', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    const receipt = '{"pr":{"number":212,"url":"https://forge/acme/nails/pulls/212","state":"merged"},'
        '"tests":"passed","diff":{"files":6,"added":184,"removed":21},"commit":"9f2c1aa0b1"}';
    await tester.pumpWidget(_screen(_state([
      _goal(state: 'done', readback: '{"id":"41","agreed":1795340080}', receipt: receipt, result: 'done'),
      ..._thread,
    ])));
    await tester.pumpAndSettle();
    await _openGoal(tester);
    expect(find.text('PR #212 is merged.'), findsOneWidget);
    expect(find.text('Merged into main'), findsOneWidget);
    expect(find.text('9f2c1aa · 6 files · +184 −21'), findsOneWidget);
    expect(find.text('Tests pass'), findsOneWidget);
    expect(find.text('Open PR #212'), findsOneWidget);
    semantics.dispose();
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

  testWidgets('a done goal without a receipt keeps today\'s thread', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state([
      _goal(state: 'done', readback: '{"id":"41","agreed":1795340080}', result: 'done'),
      ..._thread,
    ])));
    await tester.pumpAndSettle();
    await _openGoal(tester);
    expect(find.byType(ReceiptCard), findsNothing);
    expect(find.textContaining('Plan: three tasks'), findsOneWidget);
    semantics.dispose();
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
