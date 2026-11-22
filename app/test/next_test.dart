import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/home.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/derive.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["agent-terminal-host","mirror","{pane}"]}';

/// nails: codex waiting on a question, claude finished and unopened, hermes
/// working; screens: a second codex waiting on a question, older than nails'.
const _fleet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"nails","repo":"nails","linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"blocked","completion_seq":2,"state_change_seq":30},"title":"Fix the build","size":null,"seen":true},
   {"id":"w1:p2","tab":2,"kind":{"kind":"agent","harness":{"name":"claude"},"status":"done","completion_seq":3,"state_change_seq":12},"title":"Devices","size":null,"seen":false},
   {"id":"w1:p3","tab":3,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working","completion_seq":1,"state_change_seq":4},"title":"Store screenshots","size":null,"seen":true},
   {"id":"w1:p4","tab":4,"kind":{"kind":"shell"},"title":"","size":null,"seen":true}]},
 {"id":"w2","label":"screens","repo":"nails","linked_worktree":true,"panes":[
   {"id":"w2:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"blocked","completion_seq":0,"state_change_seq":9},"title":"Booking copy","size":null,"seen":true}]},
 {"id":"w3","label":"workspace","repo":null,"linked_worktree":false,"panes":[
   {"id":"w3:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"other","raw":"opencode"},"status":"done","completion_seq":7,"state_change_seq":11},"title":"Nails","size":null,"seen":true}]}]}''';

/// claude finishes while the terminal is open: the queue goes from none to one.
const _claudeFinishes = r'''{"type":"changed","revision":4,"workspace":"w1","pane":{"id":"w1:p2","tab":2,"kind":{"kind":"agent","harness":{"name":"claude"},"status":"done","completion_seq":3,"state_change_seq":13},"title":"Devices","size":null,"seen":false}}''';

/// Only hermes works, so nobody is waiting on you.
const _quiet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"nails","repo":"nails","linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working","completion_seq":1,"state_change_seq":4},"title":"Fix the build","size":null,"seen":true}]}]}''';

/// nails has a board: codex works on but put #6 on hold for you, so it waits on
/// you whatever its own screen says.
const _heldFleet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"nails","repo":"nails","linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"working","completion_seq":2,"state_change_seq":30},"title":"Add reminder_at to bookings","size":null,"seen":false,"member":{"worker_of":"w1:p9","hold":"6"}},
   {"id":"w1:p2","tab":2,"kind":{"kind":"agent","harness":{"name":"claude"},"status":"working","completion_seq":3,"state_change_seq":12},"title":"Send the reminder","size":null,"seen":false,"member":{"worker_of":"w1:p9"}}],
 "channel":{"id":"nails","on_hold":1,"in_play":4}}]}''';

/// The same hold in a workspace whose host runs no board (no `channel`).
const _heldNoBoard = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"nails","repo":"nails","linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"working","completion_seq":2,"state_change_seq":30},"title":"Add reminder_at to bookings","size":null,"seen":false,"member":{"hold":"6"}}]}]}''';

AppState _state({List<String> extra = const [], String fleet = _fleet}) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(fleet))));
  for (final line in extra) {
    state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(line))));
  }
  return reduce(state, ConnectionEvent(Connection.live));
}

List<String> _ids(List<Pane> queue) => [for (final pane in queue) pane.id];

Widget _frame(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Material(color: AtColors.bg, child: child),
    );

Widget _home(AppState state, {ValueChanged<Pane>? onNext}) => HomeScreen(
      state: state,
      settings: const Settings(),
      onOpenAgent: (_) {},
      onOpenWorkspace: (_) {},
      onAgentMenu: (_) {},
      onHomeMenu: () {},
      onSettings: () {},
      onRetry: () {},
      onPairAgain: () {},
      onNext: onNext,
    );

Widget _terminal(AppState state, {String paneId = 'w1:p1', ValueChanged<Pane>? onNext, Map<String, int> skipped = const {}}) =>
    TerminalScreen(
      state: state,
      paneId: paneId,
      native: FakeAtNative(),
      initialView: TerminalView.zen,
      openRaw: (_) async => throw StateError('the zen view never opens a session'),
      onSend: (_) => true,
      onResend: (_) {},
      onAnswer: (_) {},
      onStop: () {},
      onBack: () {},
      onRetry: () {},
      onSwitch: (_) {},
      onNext: onNext,
      skipped: skipped,
    );

void main() {
  setUp(() => TestWidgetsFlutterBinding.ensureInitialized());

  group('ready queue', () {
    test('needs you first, then finished, oldest first', () {
      expect(_ids(readyQueue(_state())), ['w2:p1', 'w1:p1', 'w1:p2']);
    });

    test('leaves out the pane on screen', () {
      expect(_ids(readyQueue(_state(), exclude: 'w2:p1')), ['w1:p1', 'w1:p2']);
    });

    test('a skipped agent waits at the back, in the order skipped', () {
      final queue = readyQueue(_state(), skipped: {'w1:p1': 30, 'w2:p1': 9});
      expect(_ids(queue), ['w1:p2', 'w1:p1', 'w2:p1']);
    });

    test('a skip stops counting once the agent changes state', () {
      expect(_ids(readyQueue(_state(), skipped: {'w1:p1': 29})), ['w2:p1', 'w1:p1', 'w1:p2']);
    });

    test('a hold counts as needs you, whatever the agent\'s own screen says', () {
      final state = _state(fleet: _heldFleet);
      final codex = state.paneById('w1:p1')!;
      expect(codex.status, AgentStatus.working);
      expect(codex.shown, AgentStatus.blocked, reason: 'the task waits on the person');
      expect(_ids(readyQueue(state)), ['w1:p1']);
    });
  });

  group('where Next lands', () {
    test('a hold opens its workspace\'s channel, not the terminal', () {
      final state = _state(fleet: _heldFleet);
      final target = nextTarget(state, state.paneById('w1:p1')!);
      expect(target, isA<NextChannel>());
      expect((target as NextChannel).workspace.id, 'w1');
    });

    test('an agent waiting on its own question opens its terminal', () {
      final state = _state();
      expect(nextTarget(state, state.paneById('w1:p1')!), isA<NextTerminal>());
      expect(nextTarget(state, state.paneById('w2:p1')!), isA<NextTerminal>());
    });

    test('a hold with no board to answer it in opens the terminal', () {
      final state = _state(fleet: _heldNoBoard);
      expect(state.paneById('w1:p1')!.shown, AgentStatus.blocked);
      expect(nextTarget(state, state.paneById('w1:p1')!), isA<NextTerminal>());
    });
  });

  group('Home foot', () {
    testWidgets('counts who waits and opens the first one', (tester) async {
      final opened = <String>[];
      await tester.pumpWidget(_frame(_home(_state(), onNext: (pane) => opened.add(pane.id))));
      await tester.pumpAndSettle();

      expect(find.text('3 ready'), findsOneWidget);
      expect(find.text('2 need you · 1 finished'), findsOneWidget);
      await tester.tap(find.text('Next'));
      expect(opened, ['w2:p1']);
    });

    testWidgets('is not there when nobody waits', (tester) async {
      await tester.pumpWidget(_frame(_home(_state(fleet: _quiet), onNext: (_) {})));
      await tester.pumpAndSettle();

      expect(find.text('Next'), findsNothing);
      expect(find.textContaining('ready'), findsNothing);
    });
  });

  group('terminal next row', () {
    testWidgets('names the agent waiting after this one, and switches to it', (tester) async {
      final opened = <String>[];
      await tester.pumpWidget(_frame(_terminal(_state(), onNext: (pane) => opened.add(pane.id))));
      await tester.pumpAndSettle();

      expect(find.text('next'), findsOneWidget);
      expect(find.text('codex 02'), findsOneWidget);
      expect(find.text('screens · needs you'), findsOneWidget);
      expect(find.text('+1'), findsOneWidget);
      await tester.tap(find.text('next'));
      expect(opened, ['w2:p1']);
    });

    testWidgets('is not there when the queue is empty', (tester) async {
      await tester.pumpWidget(_frame(_terminal(_state(fleet: _quiet), onNext: (_) {})));
      await tester.pumpAndSettle();

      expect(find.text('next'), findsNothing);
    });

    testWidgets('is simply there when the terminal opens, and grows in when one turns ready', (tester) async {
      await tester.pumpWidget(_frame(_terminal(_state(fleet: _quiet), onNext: (_) {})));
      await tester.pumpAndSettle();
      expect(find.text('next'), findsNothing);

      await tester.pumpWidget(_frame(_terminal(_state(extra: const [_claudeFinishes]), onNext: (_) {})));
      final closed = tester.getTopLeft(find.text('next')).dy;
      await tester.pumpAndSettle();
      final open = tester.getTopLeft(find.text('next')).dy;
      expect(open, lessThan(closed), reason: 'the row grows upward out of the foot');
      expect(closed - open, closeTo(52, 4));
    });

    testWidgets('folds shut over time when the last one is answered elsewhere', (tester) async {
      await tester.pumpWidget(_frame(_terminal(_state(), onNext: (_) {})));
      await tester.pumpAndSettle();
      await tester.pumpWidget(_frame(_terminal(_state(fleet: _quiet), onNext: (_) {})));
      await tester.pump(const Duration(milliseconds: 110));
      final slot = find.ancestor(of: find.text('next'), matching: find.byType(SizeTransition)).first;
      expect(tester.getSize(slot).height, inExclusiveRange(4, 48), reason: 'half way, not a snap');
      await tester.pumpAndSettle();
      expect(find.text('next'), findsNothing);
    });

    testWidgets('a terminal that opens with a row does not animate it', (tester) async {
      await tester.pumpWidget(_frame(_terminal(_state(), onNext: (_) {})));
      final first = tester.getTopLeft(find.text('next')).dy;
      await tester.pumpAndSettle();

      expect(tester.getTopLeft(find.text('next')).dy, first);
    });
  });
}
