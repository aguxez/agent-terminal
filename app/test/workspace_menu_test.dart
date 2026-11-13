import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/home.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/screens/workspace_menu.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _hermes = Launcher(kind: 'hermes', args: ['--tui']);

Pane _pane(String id) => Pane(
      id: id,
      tab: 1,
      kind: const AgentKind(
        harness: HermesHarness(),
        status: AgentStatus.idle,
        completionSeq: 0,
        stateChangeSeq: 0,
      ),
      title: '',
      size: null,
      seen: true,
    );

Workspace _workspace({String? path = '/home/aguxez/src/datfit'}) => Workspace(
      id: 'w1',
      label: 'datfit',
      repo: 'datfit',
      linkedWorktree: false,
      path: path,
      panes: [_pane('w1:p1')],
    );

AppState _state({
  Connection connection = Connection.live,
  List<Launcher> launchers = const [_hermes],
  Workspace? workspace,
  AgentStart? starting,
  StartFailure? failure,
  String? startedPane,
}) =>
    AppState(
      connection: connection,
      host: 'devbox',
      session: 'pi',
      workspaces: [workspace ?? _workspace()],
      launchers: launchers,
      starting: starting,
      startFailure: failure,
      startedPane: startedPane,
    );

Widget _frame(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Material(color: AtColors.bg, child: child),
    );

Widget _sheet(Widget child) =>
    _frame(Align(alignment: Alignment.bottomCenter, child: SizedBox(width: 412, child: child)));

Widget _home(
  AppState state, {
  required void Function(Workspace) onOpen,
  void Function(Workspace)? onDrawer,
  void Function(Pane)? onAgent,
}) =>
    HomeScreen(
      state: state,
      settings: const Settings(),
      onOpenAgent: onAgent ?? (_) {},
      onOpenWorkspace: onOpen,
      onOpenDrawer: onDrawer,
      onAgentMenu: (_) {},
      onHomeMenu: () {},
      onSettings: () {},
      onRetry: () {},
      onPairAgain: () {},
    );

void main() {
  testWidgets('close requires a slide, reports refusal, and resets after a dropped link', (tester) async {
    var commits = 0;
    Future<void> show(AppState state) => tester.pumpWidget(_sheet(WorkspaceMenu(
      state: state, workspace: _workspace(), onStart: (_) {}, onClose: () => commits++,
    )));
    await show(_state());
    await tester.tap(find.text('Close workspace'));
    await tester.pumpAndSettle();
    expect(find.text('Close datfit?'), findsOneWidget);
    final knob = find.bySemanticsLabel('Close datfit').last;
    await tester.tap(knob);
    await tester.pumpAndSettle();
    expect(commits, 0);
    await tester.drag(knob, const Offset(320, 0));
    await tester.pumpAndSettle();
    expect(commits, 1);

    final sent = _state().copyWith(workspaceClosure: const CloseWorkspaceSent(request: 7, workspace: 'w1', name: 'datfit'));
    await show(sent);
    await tester.pumpAndSettle();
    expect(find.text('closing …'), findsOneWidget);
    await tester.drag(find.bySemanticsLabel('Close datfit').last, const Offset(320, 0));
    expect(commits, 1, reason: 'a close in flight cannot send twice');
    final refused = reduce(sent, const ServerEvent(CloseWorkspaceFailedMsg(request: 7, reason: 'workspace not found')));
    await show(refused);
    await tester.pumpAndSettle();
    expect(find.text('workspace not found'), findsOneWidget);
    expect(find.text('slide to close'), findsOneWidget);
    expect(reduce(sent, const ServerEvent(WorkspaceClosedMsg(request: 6, workspace: 'w1'))).workspaceClosure, same(sent.workspaceClosure));
    expect(reduce(sent, const ServerEvent(WorkspaceClosedMsg(request: 7, workspace: 'w2'))).workspaceClosure, same(sent.workspaceClosure));
    final dropped = reduce(sent, const ConnectionEvent(Connection.reconnecting));
    await show(dropped);
    await tester.pumpAndSettle();
    expect(find.text('the connection dropped'), findsOneWidget);
    await tester.drag(find.bySemanticsLabel('Close datfit').last, const Offset(320, 0));
    expect(commits, 1);
    await show(reduce(sent, const ServerEvent(WorkspaceClosedMsg(request: 7, workspace: 'w1'))));
    await tester.pump();
    expect(find.text('datfit closed'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('close is disabled while offline', (tester) async {
    var commits = 0;
    await tester.pumpWidget(_sheet(WorkspaceMenu(
      state: _state(connection: Connection.offline), workspace: _workspace(),
      onStart: (_) {}, onClose: () => commits++,
    )));
    await tester.tap(find.text('Close workspace'));
    await tester.pumpAndSettle();
    expect(find.text('Close datfit?'), findsNothing);
    expect(commits, 0);
  });

  group('holding a workspace name', () {
    testWidgets('a tap opens the drawer, not the menu; a 450 ms hold opens the menu', (tester) async {
      final opened = <String>[];
      final drawers = <String>[];
      await tester.pumpWidget(_frame(_home(_state(), onOpen: (w) => opened.add(w.id), onDrawer: (w) => drawers.add(w.id))));

      await tester.tap(find.text('datfit'));
      await tester.pumpAndSettle();
      expect(opened, isEmpty);
      expect(drawers, ['w1']);

      final gesture = await tester.startGesture(tester.getCenter(find.text('datfit')));
      await tester.pump(const Duration(milliseconds: 400));
      expect(opened, isEmpty, reason: 'the hold is 450 ms');
      final pressed = tester.widget<AnimatedScale>(
        find.ancestor(of: find.text('datfit'), matching: find.byType(AnimatedScale)).first,
      );
      expect(pressed.scale, 0.97, reason: 'the name presses in while held');
      final tile = tester.widget<AnimatedScale>(
        find.ancestor(of: find.byType(AgentTile), matching: find.byType(AnimatedScale)).first,
      );
      expect(tile.scale, 1, reason: 'the name presses in, not the tiles beside it');

      await tester.pump(const Duration(milliseconds: 100));
      expect(opened, ['w1']);
      await gesture.up();
      await tester.pumpAndSettle();
      expect(drawers, ['w1'], reason: 'the release that ends a hold is not a tap');
    });

    testWidgets('a tap anywhere on the row opens the drawer and presses the name in; a tile keeps its tap', (tester) async {
      final drawers = <String>[];
      final agents = <String>[];
      await tester.pumpWidget(_frame(_home(
        _state(),
        onOpen: (_) {},
        onDrawer: (w) => drawers.add(w.id),
        onAgent: (p) => agents.add(p.id),
      )));
      final row = tester.getRect(find.byType(HoldRow));
      final tile = tester.getRect(find.byType(AgentTile));
      final gap = Offset(tile.left - 30, tile.center.dy);
      expect(row.contains(gap), isTrue);

      final gesture = await tester.startGesture(gap);
      await tester.pump(const Duration(milliseconds: 60));
      final name = tester.widget<AnimatedScale>(
        find.ancestor(of: find.text('datfit'), matching: find.byType(AnimatedScale)).first,
      );
      expect(name.scale, 0.97, reason: 'the name stands for the row it heads');
      await gesture.up();
      await tester.pumpAndSettle();
      expect(drawers, ['w1']);

      await tester.tap(find.byType(AgentTile));
      await tester.pumpAndSettle();
      expect(agents, ['w1:p1']);
      expect(drawers, ['w1'], reason: 'a tile opens its agent, not the drawer');
    });

    testWidgets('moving the finger cancels the hold', (tester) async {
      final opened = <String>[];
      await tester.pumpWidget(_frame(_home(_state(), onOpen: (w) => opened.add(w.id))));

      final gesture = await tester.startGesture(tester.getCenter(find.text('datfit')));
      await tester.pump(const Duration(milliseconds: 100));
      await gesture.moveBy(const Offset(0, 80));
      await tester.pump(const Duration(milliseconds: 600));
      expect(opened, isEmpty);
      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets('a screen reader taps the name for the drawer and long-presses it for the menu', (tester) async {
      final handle = tester.ensureSemantics();
      final opened = <String>[];
      final drawers = <String>[];
      await tester.pumpWidget(_frame(_home(_state(), onOpen: (w) => opened.add(w.id), onDrawer: (w) => drawers.add(w.id))));

      final node = tester.getSemantics(find.bySemanticsLabel('datfit, 1 agent'));
      final data = node.getSemanticsData();
      expect(data.hasAction(SemanticsAction.tap), isTrue);
      expect(data.hasAction(SemanticsAction.longPress), isTrue);

      node.owner!.performAction(node.id, SemanticsAction.tap);
      await tester.pumpAndSettle();
      expect(drawers, ['w1']);
      expect(opened, isEmpty);
      node.owner!.performAction(node.id, SemanticsAction.longPress);
      await tester.pumpAndSettle();
      expect(opened, ['w1']);
      handle.dispose();
    });
  });

  group('the workspace menu', () {
    testWidgets('names the folder, then the agents the host can start', (tester) async {
      final started = <Launcher>[];
      await tester.pumpWidget(_sheet(WorkspaceMenu(
        onClose: () {},
        state: _state(),
        workspace: _workspace(),
        onStart: started.add,
      )));
      await tester.pumpAndSettle();

      expect(find.text('~/src/datfit'), findsOneWidget);
      expect(find.text('Agents'), findsOneWidget);
      expect(find.text('1 registered'), findsOneWidget);

      await tester.tap(find.text('Agents'));
      await tester.pumpAndSettle();
      expect(find.text('hermes'), findsOneWidget);
      expect(find.text('hermes --tui'), findsOneWidget);
      expect(find.text('start'), findsOneWidget);

      await tester.tap(find.text('start'));
      await tester.pumpAndSettle();
      expect(started, hasLength(1));
      expect(started.single.kind, 'hermes');
    });

    testWidgets('back returns to the menu, as system Back does', (tester) async {
      await tester.pumpWidget(_sheet(WorkspaceMenu(
        onClose: () {},
        state: _state(),
        workspace: _workspace(),
        onStart: (_) {},
      )));
      await tester.tap(find.text('Agents'));
      await tester.pumpAndSettle();
      expect(find.text('hermes'), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('Back to datfit'));
      await tester.pumpAndSettle();
      expect(find.text('hermes'), findsNothing);
      expect(find.text('1 registered'), findsOneWidget);

      await tester.tap(find.text('Agents'));
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('hermes'), findsNothing);
      expect(find.text('1 registered'), findsOneWidget);
    });

    testWidgets('while starting, every row and back are muted and inert', (tester) async {
      final started = <Launcher>[];
      await tester.pumpWidget(_sheet(WorkspaceMenu(
        onClose: () {},
        state: _state(starting: const AgentStart(request: 1, workspace: 'w1', kind: 'hermes')),
        workspace: _workspace(),
        onStart: started.add,
      )));
      await tester.tap(find.text('Agents'));
      await tester.pumpAndSettle();

      expect(find.text('starting …'), findsOneWidget);
      expect(find.text('start'), findsNothing);
      await tester.tap(find.text('hermes'));
      await tester.tap(find.bySemanticsLabel('Back to datfit'));
      await tester.pumpAndSettle();
      expect(started, isEmpty);
      expect(find.text('starting …'), findsOneWidget, reason: 'back does nothing mid-start');
      expect(tester.widget<Text>(find.text('starting …')).style?.color, AtColors.mu);
    });

    testWidgets('offline mutes the rows and says nothing can start', (tester) async {
      final started = <Launcher>[];
      await tester.pumpWidget(_sheet(WorkspaceMenu(
        onClose: () {},
        state: _state(connection: Connection.offline),
        workspace: _workspace(),
        onStart: started.add,
      )));
      await tester.tap(find.text('Agents'));
      await tester.pumpAndSettle();

      expect(find.text('// devbox is offline, so nothing can start'), findsOneWidget);
      await tester.tap(find.text('hermes'));
      await tester.pumpAndSettle();
      expect(started, isEmpty);
      expect(tester.widget<Text>(find.text('start')).style?.color, AtColors.mu);
    });

    testWidgets('reconnecting shows the hollow ring, and starts nothing', (tester) async {
      final started = <Launcher>[];
      await tester.pumpWidget(_sheet(WorkspaceMenu(
        onClose: () {},
        state: _state(connection: Connection.reconnecting),
        workspace: _workspace(),
        onStart: started.add,
      )));
      await tester.tap(find.text('Agents'));
      await tester.pumpAndSettle();

      expect(find.text('// reconnecting to devbox'), findsOneWidget);
      expect(tester.widget<StatusDot>(find.byType(StatusDot)).hollow, isTrue);
      await tester.tap(find.text('hermes'));
      expect(started, isEmpty);
    });

    testWidgets("a failure shows the host's reason and offers start again", (tester) async {
      await tester.pumpWidget(_sheet(WorkspaceMenu(
        onClose: () {},
        state: _state(failure: const StartFailure(kind: 'hermes', reason: 'agent_name_taken')),
        workspace: _workspace(),
        onStart: (_) {},
      )));
      await tester.tap(find.text('Agents'));
      await tester.pumpAndSettle();

      expect(find.text("// hermes didn't start"), findsOneWidget);
      expect(find.text('agent_name_taken'), findsOneWidget);
      expect(find.text('start'), findsOneWidget);
      expect(tester.widget<Text>(find.text('start')).style?.color, AtColors.ink);
    });

    testWidgets('a host with no launchers says so, on both levels', (tester) async {
      await tester.pumpWidget(_sheet(WorkspaceMenu(
        onClose: () {},
        state: _state(launchers: const []),
        workspace: _workspace(),
        onStart: (_) {},
      )));
      await tester.pumpAndSettle();
      expect(find.text('0 registered'), findsOneWidget);

      await tester.tap(find.text('Agents'));
      await tester.pumpAndSettle();
      expect(find.text('// devbox offers no agents'), findsOneWidget);
    });

    testWidgets('a workspace without a folder shows none', (tester) async {
      final workspace = _workspace(path: null);
      await tester.pumpWidget(_sheet(WorkspaceMenu(
        onClose: () {},
        state: _state(workspace: workspace),
        workspace: workspace,
        onStart: (_) {},
      )));
      await tester.pumpAndSettle();
      expect(find.text('~/src/datfit'), findsNothing);
      expect(find.text('1 registered'), findsOneWidget);
    });

    testWidgets('the sheet closes on the pane the host started', (tester) async {
      String? popped;
      final started = ValueNotifier<String?>(null);
      addTearDown(started.dispose);
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => Material(
            color: AtColors.bg,
            child: GestureDetector(
              key: const ValueKey('open'),
              behavior: HitTestBehavior.opaque,
              onTap: () async {
                popped = await showModalBottomSheet<String>(
                  context: context,
                  backgroundColor: const Color(0x00000000),
                  barrierColor: AtColors.scrim,
                  isScrollControlled: true,
                  builder: (_) => ValueListenableBuilder<String?>(
                    valueListenable: started,
                    builder: (_, pane, _) => WorkspaceMenu(
                      onClose: () {},
                      state: _state(startedPane: pane),
                      workspace: _workspace(),
                      onStart: (_) {},
                      startedPane: pane,
                    ),
                  ),
                );
              },
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ));
      await tester.tap(find.byKey(const ValueKey('open')));
      await tester.pumpAndSettle();
      expect(find.text('1 registered'), findsOneWidget);

      started.value = 'w1:p4';
      await tester.pumpAndSettle();
      expect(find.text('1 registered'), findsNothing);
      expect(popped, 'w1:p4');
    });
  });

  testWidgets('a just-started agent says where it runs, composer ready', (tester) async {
    await tester.pumpWidget(_frame(TerminalScreen(
      state: _state(),
      paneId: 'w1:p1',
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
      startedIn: '~/src/datfit',
    )));
    await tester.pumpAndSettle();

    expect(find.text('// started in ~/src/datfit'), findsOneWidget);
    expect(find.text('// no turns in this snapshot'), findsNothing);
    expect(find.text('// fetching the conversation …'), findsNothing);
    expect(tester.widget<TextField>(find.byType(TextField)).focusNode?.hasFocus, isTrue);
  });
}
