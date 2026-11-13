import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/agent_menu.dart';
import 'package:agent_terminal/screens/home.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Pane _pane(String id, {AgentStatus status = AgentStatus.idle}) => Pane(
      id: id,
      tab: 1,
      kind: AgentKind(
        harness: const HermesHarness(),
        status: status,
        completionSeq: 0,
        stateChangeSeq: 0,
      ),
      title: '',
      size: null,
      seen: true,
    );

const _shell = Pane(id: 'w1:p9', tab: 1, kind: ShellKind(), title: '', size: null, seen: true);

Workspace _workspace(List<Pane> panes) => Workspace(
      id: 'w1',
      label: 'datfit',
      repo: 'datfit',
      linkedWorktree: false,
      path: '/home/aguxez/src/datfit',
      panes: panes,
    );

AppState _state({
  Connection connection = Connection.live,
  List<Pane>? panes,
  Termination? termination,
}) =>
    AppState(
      connection: connection,
      host: 'devbox',
      session: 'pi',
      workspaces: [_workspace(panes ?? [_pane('w1:p1')])],
      termination: termination,
    );

Widget _frame(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Material(color: AtColors.bg, child: child),
    );

Widget _menu(AppState state, {VoidCallback? onTerminate, Pane? pane}) => _frame(Align(
      alignment: Alignment.bottomCenter,
      child: SizedBox(
        width: 412,
        child: AgentMenu(
          state: state,
          pane: pane ?? _pane('w1:p1'),
          name: 'hermes 01',
          path: 'datfit › tab 1 › hermes 01',
          onTerminate: onTerminate ?? () {},
        ),
      ),
    ));

Widget _home(AppState state, {void Function(Pane)? onOpen, void Function(Pane)? onHold}) => HomeScreen(
      state: state,
      settings: const Settings(),
      onOpenAgent: onOpen ?? (_) {},
      onOpenWorkspace: (_) {},
      onAgentMenu: onHold ?? (_) {},
      onHomeMenu: () {},
      onSettings: () {},
      onRetry: () {},
      onPairAgain: () {},
    );

Finder get _knob => find.bySemanticsLabel('Terminate hermes 01').last;

Future<void> _toConfirm(WidgetTester tester) async {
  await tester.tap(find.text('Terminate'));
  await tester.pumpAndSettle();
}

void main() {
  group('an agent icon on Home', () {
    testWidgets('a tap opens the sheet; a 450 ms hold opens its options', (tester) async {
      final opened = <String>[], held = <String>[];
      await tester.pumpWidget(_frame(_home(_state(), onOpen: (p) => opened.add(p.id), onHold: (p) => held.add(p.id))));

      await tester.tap(find.bySemanticsLabel('hermes 01, resting'));
      await tester.pumpAndSettle();
      expect(opened, ['w1:p1']);
      expect(held, isEmpty);

      final gesture = await tester.startGesture(tester.getCenter(find.bySemanticsLabel('hermes 01, resting')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(held, isEmpty, reason: 'the hold is 450 ms');
      await tester.pump(const Duration(milliseconds: 100));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(held, ['w1:p1']);
      expect(opened, ['w1:p1'], reason: 'lifting after a hold is not a tap');
    });

    testWidgets('a screen reader taps for the sheet and long-presses for the options', (tester) async {
      final handle = tester.ensureSemantics();
      final opened = <String>[], held = <String>[];
      await tester.pumpWidget(_frame(_home(_state(), onOpen: (p) => opened.add(p.id), onHold: (p) => held.add(p.id))));

      final node = tester.getSemantics(find.bySemanticsLabel('hermes 01, resting'));
      node.owner!.performAction(node.id, SemanticsAction.tap);
      node.owner!.performAction(node.id, SemanticsAction.longPress);
      await tester.pumpAndSettle();
      expect(opened, ['w1:p1']);
      expect(held, ['w1:p1']);
      handle.dispose();
    });

    testWidgets('up to three tiles sit in place; past three the row keeps two and counts the rest', (tester) async {
      await tester.pumpWidget(_frame(SizedBox(
        width: 412,
        child: _home(_state(panes: [_pane('w1:p1'), _pane('w1:p2'), _shell])),
      )));
      expect(find.byType(AgentTile), findsNWidgets(2));
      expect(find.bySemanticsLabel('1 shell'), findsOneWidget);
      expect(find.textContaining('+'), findsNothing);

      final many = [
        for (var i = 1; i <= 4; i++) _pane('w1:p$i'),
        _pane('w1:p5', status: AgentStatus.blocked),
        _shell,
      ];
      await tester.pumpWidget(_frame(SizedBox(width: 412, child: _home(_state(panes: many)))));
      expect(find.byWidgetPredicate((w) => w is SingleChildScrollView && w.scrollDirection == Axis.horizontal),
          findsNothing, reason: 'the sideways strip is gone');
      expect(find.byType(AgentTile), findsNWidgets(2));
      expect(find.bySemanticsLabel(RegExp('needs you')), findsOneWidget, reason: 'needs-you sorts first, so it never folds');
      expect(find.text('+4'), findsOneWidget, reason: 'three agents and a shell folded');
      expect(find.bySemanticsLabel('4 more in datfit'), findsOneWidget);
      expect(tester.getSize(find.bySemanticsLabel('hermes 01, resting')).height, AtSizes.tileSize,
          reason: 'the row keeps its height instead of wrapping');
    });
  });

  group('the agent menu', () {
    testWidgets('names the agent and offers Terminate', (tester) async {
      await tester.pumpWidget(_menu(_state()));
      await tester.pumpAndSettle();
      expect(find.text('datfit › tab 1 › hermes 01'), findsOneWidget);
      expect(find.text('Terminate'), findsOneWidget);
      expect(find.text('stops hermes and closes its pane'), findsOneWidget);
    });

    testWidgets('the confirm warns, and back returns to the options', (tester) async {
      await tester.pumpWidget(_menu(_state(panes: [_pane('w1:p1', status: AgentStatus.working)]),
          pane: _pane('w1:p1', status: AgentStatus.working)));
      await _toConfirm(tester);
      expect(find.text('Terminate hermes 01?'), findsOneWidget);
      expect(find.text("// it stops mid-task and its pane closes on devbox. this can't be undone."), findsOneWidget);
      expect(find.text('slide to terminate'), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('Back to options'));
      await tester.pumpAndSettle();
      expect(find.text('Terminate hermes 01?'), findsNothing);

      await _toConfirm(tester);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Terminate hermes 01?'), findsNothing, reason: 'system Back steps back too');
      expect(find.text('Terminate'), findsOneWidget);
    });

    testWidgets('a short slide springs back; past 85% it commits', (tester) async {
      var commits = 0;
      await tester.pumpWidget(_menu(_state(), onTerminate: () => commits++));
      await _toConfirm(tester);

      final start = tester.getCenter(_knob);
      await tester.dragFrom(start, const Offset(200, 0));
      await tester.pumpAndSettle();
      expect(commits, 0);
      expect(tester.getCenter(_knob), start, reason: 'it springs back to the start');

      await tester.dragFrom(start, const Offset(400, 0));
      await tester.pumpAndSettle();
      expect(commits, 1);
    });

    testWidgets('a plain tap only nudges the knob', (tester) async {
      var commits = 0;
      await tester.pumpWidget(_menu(_state(), onTerminate: () => commits++));
      await _toConfirm(tester);
      final start = tester.getCenter(_knob);

      await tester.tap(_knob);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.getCenter(_knob).dx, greaterThan(start.dx));
      await tester.pumpAndSettle();
      expect(tester.getCenter(_knob), start);
      expect(commits, 0);
    });

    testWidgets('a screen reader confirms by activating the knob', (tester) async {
      final handle = tester.ensureSemantics();
      var commits = 0;
      await tester.pumpWidget(_menu(_state(), onTerminate: () => commits++));
      await _toConfirm(tester);

      final node = tester.getSemantics(_knob);
      node.owner!.performAction(node.id, SemanticsAction.tap);
      await tester.pumpAndSettle();
      expect(commits, 1);
      handle.dispose();
    });

    testWidgets('while herdr works the knob holds at the end and back is inert', (tester) async {
      final sent = TerminateSent(request: 1, pane: 'w1:p1', name: 'hermes 01');
      await tester.pumpWidget(_menu(_state()));
      await _toConfirm(tester);
      await tester.pumpWidget(_menu(_state(termination: sent)));
      await tester.pumpAndSettle();

      expect(find.text('terminating …'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Back to options'));
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('terminating …'), findsOneWidget);
    });

    testWidgets("a refusal shows the host's words and the slide comes back", (tester) async {
      var commits = 0;
      await tester.pumpWidget(_menu(_state(), onTerminate: () => commits++));
      await _toConfirm(tester);
      await tester.pumpWidget(_menu(
        _state(termination: const TerminateRefused(pane: 'w1:p1', name: 'hermes 01', reason: 'w1:p1 is not in this session')),
        onTerminate: () => commits++,
      ));
      await tester.pumpAndSettle();

      expect(find.text("// hermes 01 wasn't terminated"), findsOneWidget);
      expect(find.text('w1:p1 is not in this session'), findsOneWidget);
      await tester.dragFrom(tester.getCenter(_knob), const Offset(400, 0));
      await tester.pumpAndSettle();
      expect(commits, 1, reason: 'it can be tried again');
    });

    testWidgets('offline, Terminate is muted and says why', (tester) async {
      await tester.pumpWidget(_menu(_state(connection: Connection.offline)));
      await tester.pumpAndSettle();
      expect(find.text('// devbox is offline, so nothing can be terminated'), findsOneWidget);
      await _toConfirm(tester);
      expect(find.text('Terminate hermes 01?'), findsNothing);
      expect(tester.widget<Text>(find.text('Terminate')).style?.color, AtColors.mu);
    });

    testWidgets('done says so, then the sheet closes on its own', (tester) async {
      final termination = ValueNotifier<Termination?>(null);
      addTearDown(termination.dispose);
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => Material(
            color: AtColors.bg,
            child: GestureDetector(
              key: const ValueKey('open'),
              behavior: HitTestBehavior.opaque,
              onTap: () => showModalBottomSheet<void>(
                context: context,
                backgroundColor: const Color(0x00000000),
                isScrollControlled: true,
                builder: (_) => ValueListenableBuilder<Termination?>(
                  valueListenable: termination,
                  builder: (_, value, _) => AgentMenu(
                    state: _state(termination: value),
                    pane: _pane('w1:p1'),
                    name: 'hermes 01',
                    path: 'datfit › tab 1 › hermes 01',
                    onTerminate: () {},
                  ),
                ),
              ),
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ));
      await tester.tap(find.byKey(const ValueKey('open')));
      await tester.pumpAndSettle();
      await _toConfirm(tester);

      termination.value = const TerminateDone(pane: 'w1:p1', name: 'hermes 01');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('hermes 01 terminated'), findsOneWidget);
      await tester.pump(AgentMenu.doneHold);
      await tester.pumpAndSettle();
      expect(find.text('Terminate hermes 01?'), findsNothing);
    });
  });

  group('terminate state', () {
    const sent = TerminateSent(request: 3, pane: 'w1:p1', name: 'hermes 01');

    test('only the answer to this request counts', () {
      final state = _state(termination: sent);
      expect(reduce(state, const ServerEvent(TerminatedMsg(request: 2, pane: 'w1:p1'))).termination, same(sent));
      expect(
        reduce(state, const ServerEvent(TerminatedMsg(request: 3, pane: 'w1:p1'))).termination,
        isA<TerminateDone>().having((d) => d.name, 'name', 'hermes 01'),
      );
      expect(
        reduce(state, const ServerEvent(TerminateFailedMsg(request: 3, reason: 'nope'))).termination,
        isA<TerminateRefused>().having((r) => r.reason, 'reason', 'nope'),
      );
    });

    test('a dropped connection ends a terminate in flight', () {
      final next = reduce(_state(termination: sent), const ConnectionEvent(Connection.reconnecting));
      expect(next.termination, isA<TerminateRefused>().having((r) => r.reason, 'reason', 'the connection dropped'));
      expect(canTerminate(next), isFalse, reason: 'not while reconnecting');
    });

    test('one terminate at a time, and only live', () {
      expect(canTerminate(_state()), isTrue);
      expect(canTerminate(_state(termination: sent)), isFalse);
      expect(canTerminate(_state(connection: Connection.offline)), isFalse);
    });
  });
}
