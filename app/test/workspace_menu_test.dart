import 'dart:ui' show Tristate;

import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/home.dart';
import 'package:agent_terminal/screens/menu_parts.dart';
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
      expect(find.text('New agent'), findsOneWidget);
      expect(find.text('1 registered'), findsOneWidget);

      await tester.tap(find.text('New agent'));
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
      await tester.tap(find.text('New agent'));
      await tester.pumpAndSettle();
      expect(find.text('hermes'), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('Back to datfit'));
      await tester.pumpAndSettle();
      expect(find.text('hermes'), findsNothing);
      expect(find.text('1 registered'), findsOneWidget);

      await tester.tap(find.text('New agent'));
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
      await tester.tap(find.text('New agent'));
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
      await tester.tap(find.text('New agent'));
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
      await tester.tap(find.text('New agent'));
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
      await tester.tap(find.text('New agent'));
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

      await tester.tap(find.text('New agent'));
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

  group('New worktree', () {
    const claude = Launcher(kind: 'claude', args: []);
    Workspace main() => Workspace(
          id: 'w1',
          label: 'nails',
          repo: '/home/aguxez/workspace/nails-development/.git',
          linkedWorktree: false,
          path: '/home/aguxez/workspace/nails-development',
          panes: [_pane('w1:p1')],
        );

    Widget menu(
      AppState state, {
      Workspace? workspace,
      int startAt = 1,
      String worktreeStart = '',
      void Function(String, String?, String?)? onCreate,
      ValueChanged<String>? onPick,
      bool offered = true,
    }) =>
        _sheet(WorkspaceMenu(
          onClose: () {},
          state: state,
          workspace: workspace ?? main(),
          onStart: (_) {},
          onCreateWorktree: offered ? onCreate ?? (_, _, _) {} : null,
          worktreeStart: worktreeStart,
          onWorktreeStart: onPick,
          startAt: startAt,
        ));

    AppState state({WorktreeCreation? worktree, Connection connection = Connection.live}) =>
        _state(workspace: main(), launchers: const [_hermes, claude], connection: connection)
            .copyWith(worktree: worktree);

    testWidgets('is the second row, on a main git checkout only', (tester) async {
      await tester.pumpWidget(menu(state()));
      await tester.pumpAndSettle();
      final rows = ['New agent', 'New worktree', 'Close workspace'];
      final ys = [for (final r in rows) tester.getTopLeft(find.text(r)).dy];
      expect(ys, orderedEquals([...ys]..sort()), reason: 'New agent, New worktree, Close workspace');
      expect(find.text('a branch of nails, a shell in it'), findsOneWidget);

      for (final other in [
        Workspace(id: 'w2', label: 'app', repo: main().repo, linkedWorktree: true, path: '/x/app', panes: const []),
        Workspace(id: 'w3', label: 'notes', repo: null, linkedWorktree: false, path: '/x/notes', panes: const []),
      ]) {
        await tester.pumpWidget(menu(state(), workspace: other));
        await tester.pumpAndSettle();
        expect(find.text('New agent'), findsOneWidget, reason: other.label);
        expect(find.text('New worktree'), findsNothing, reason: '${other.label} has nothing to branch');
      }
      await tester.pumpWidget(menu(state(), offered: false));
      await tester.pumpAndSettle();
      expect(find.text('New worktree'), findsNothing, reason: 'a menu with no way to create offers none');
    });

    testWidgets('the form asks for a branch, a base and what to start, as icons', (tester) async {
      final sent = <(String, String?, String?)>[];
      final picks = <String>[];
      await tester.pumpWidget(menu(state(), onCreate: (b, base, start) => sent.add((b, base, start)), onPick: picks.add));
      await tester.tap(find.text('New worktree'));
      await tester.pumpAndSettle();
      expect(find.text('New worktree'), findsOneWidget, reason: 'the heading');
      final branch = find.bySemanticsLabel('Branch');
      expect(tester.widget<EditableText>(find.descendant(of: find.byType(MenuField).first, matching: find.byType(EditableText))).focusNode.hasFocus, isTrue);
      expect(find.bySemanticsLabel('Only a shell'), findsOneWidget);
      expect(find.bySemanticsLabel('Start hermes in it, hermes --tui'), findsOneWidget);
      expect(find.bySemanticsLabel('Start claude in it, claude'), findsOneWidget);
      expect(find.text('hermes'), findsNothing, reason: 'icons, not names');
      expect(find.byType(AgentLogo), findsNWidgets(2));
      expect(tester.getSemantics(find.bySemanticsLabel('Only a shell')).flagsCollection.isSelected, Tristate.isTrue);

      final create = find.widgetWithText(AtButton, 'Create worktree');
      expect(tester.widget<AtButton>(create).onPressed, isNull, reason: 'a branch is required');
      await tester.enterText(branch, 'feat/sms');
      await tester.pump();
      expect(find.text('// herdr worktree create --cwd ~/workspace/nails-development --branch feat/sms --no-focus'), findsOneWidget);
      expect(find.textContaining('herdr puts it in'), findsNothing, reason: "herdr's folder is its own business");

      await tester.tap(find.bySemanticsLabel('Start hermes in it, hermes --tui'));
      await tester.pump();
      expect(picks, ['hermes'], reason: 'the pick is remembered for next time');
      expect(find.text('// then herdr agent start hermes --kind hermes --pane <its first pane> -- --tui'), findsOneWidget);
      await tester.tap(find.widgetWithText(AtButton, 'Create worktree, start hermes'));
      await tester.enterText(find.bySemanticsLabel('Base, optional'), ' main ');
      await tester.tap(find.widgetWithText(AtButton, 'Create worktree, start hermes'));
      expect(sent, [('feat/sms', null, 'hermes'), ('feat/sms', 'main', 'hermes')]);

      await tester.tap(find.bySemanticsLabel('Only a shell'));
      await tester.pump();
      expect(find.textContaining('then herdr agent start'), findsNothing);
      await tester.tap(find.widgetWithText(AtButton, 'Create worktree'));
      expect(sent.last, ('feat/sms', 'main', null));
      expect(picks, ['hermes', '']);
    });

    testWidgets('opens on the last pick, or a shell once the host stops offering it', (tester) async {
      await tester.pumpWidget(menu(state(), startAt: 4, worktreeStart: 'claude'));
      await tester.pumpAndSettle();
      expect(tester.getSemantics(find.bySemanticsLabel('Start claude in it, claude')).flagsCollection.isSelected, Tristate.isTrue);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(menu(state(), startAt: 4, worktreeStart: 'opencode'));
      await tester.pumpAndSettle();
      expect(tester.getSemantics(find.bySemanticsLabel('Only a shell')).flagsCollection.isSelected, Tristate.isTrue);
    });

    testWidgets('while herdr works it is locked; a refusal and a failed start say why', (tester) async {
      var sends = 0;
      await tester.pumpWidget(menu(state(worktree: const WorktreeSent(request: 1, workspace: 'w1', start: 'hermes')),
          startAt: 4, worktreeStart: 'hermes', onCreate: (_, _, _) => sends++));
      await tester.pumpAndSettle();
      expect(find.text('Creating …'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Back to nails'));
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.text('Creating …'), findsOneWidget, reason: 'neither back leaves while herdr works');

      await tester.pumpWidget(menu(state(worktree: const WorktreeRefused(workspace: 'w1', reason: "fatal: 'app' is already used by worktree")), startAt: 4));
      await tester.pumpAndSettle();
      expect(find.text("// the worktree wasn't created"), findsOneWidget);
      expect(find.text("fatal: 'app' is already used by worktree"), findsOneWidget);

      await tester.pumpWidget(menu(
        state(worktree: const WorktreeDone(workspace: 'w1', made: 'w9', start: 'hermes', startFailed: 'hermes did not start: not installed')),
        startAt: 4,
        worktreeStart: 'hermes',
        onCreate: (_, _, _) => sends++,
      ));
      await tester.pumpAndSettle();
      expect(find.textContaining("// hermes didn't start"), findsOneWidget);
      expect(find.text('hermes did not start: not installed'), findsOneWidget);
      expect(tester.widget<AtButton>(find.byType(AtButton)).onPressed, isNull, reason: 'the worktree exists; Create again would only fail');
      expect(sends, 0);
    });

    testWidgets('closes on the started agent, or with nothing for a shell', (tester) async {
      final popped = <String?>[];
      final made = ValueNotifier<WorktreeCreation?>(const WorktreeSent(request: 1, workspace: 'w1'));
      addTearDown(made.dispose);
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => Material(
            color: AtColors.bg,
            child: GestureDetector(
              key: const ValueKey('open'),
              behavior: HitTestBehavior.opaque,
              onTap: () async {
                popped.add(await showModalBottomSheet<String>(
                  context: context,
                  backgroundColor: const Color(0x00000000),
                  isScrollControlled: true,
                  builder: (_) => ValueListenableBuilder<WorktreeCreation?>(
                    valueListenable: made,
                    builder: (_, worktree, _) => WorkspaceMenu(
                      onClose: () {},
                      state: state(worktree: worktree),
                      workspace: main(),
                      onStart: (_) {},
                      onCreateWorktree: (_, _, _) {},
                      startAt: 4,
                    ),
                  ),
                ));
              },
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ));
      for (final (done, pane) in [
        (const WorktreeDone(workspace: 'w1', made: 'w9', start: 'hermes', pane: 'w9:p1'), 'w9:p1'),
        (const WorktreeDone(workspace: 'w1', made: 'w10'), null),
      ]) {
        made.value = const WorktreeSent(request: 1, workspace: 'w1');
        await tester.tap(find.byKey(const ValueKey('open')));
        await tester.pumpAndSettle();
        expect(find.text('Creating …'), findsOneWidget);
        made.value = done;
        await tester.pumpAndSettle();
        expect(find.text('Creating …'), findsNothing);
        expect(popped.last, pane);
      }
      expect(popped, hasLength(2));
    });

    test('only the answer to this request counts, and a dropped link ends it', () {
      final sent = state(worktree: const WorktreeSent(request: 3, workspace: 'w1', start: 'hermes'));
      expect(reduce(sent, const ServerEvent(WorktreeCreatedMsg(request: 2, workspace: 'w9'))).worktree, same(sent.worktree));
      final done = reduce(sent, const ServerEvent(WorktreeCreatedMsg(request: 3, workspace: 'w9', pane: 'w9:p1'))).worktree;
      expect(done, isA<WorktreeDone>().having((d) => d.made, 'made', 'w9').having((d) => d.pane, 'pane', 'w9:p1').having((d) => d.start, 'start', 'hermes'));
      expect(reduce(sent, const ServerEvent(CreateWorktreeFailedMsg(request: 3, reason: 'nope'))).worktree,
          isA<WorktreeRefused>().having((r) => r.reason, 'reason', 'nope'));
      expect(reduce(sent, const ConnectionEvent(Connection.reconnecting)).worktree,
          isA<WorktreeRefused>().having((r) => r.reason, 'reason', 'the connection dropped'));
      expect(canCreateWorktree(sent), isFalse);
      expect(canCreateWorktree(state()), isTrue);
      expect(canCreateWorktree(state(connection: Connection.offline)), isFalse);
    });

    group('review screenshots', () {
      Future<void> shot(WidgetTester tester, Widget child, String path, {Future<void> Function()? before}) async {
        tester.view.physicalSize = const Size(412, 915);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await tester.pumpWidget(child);
        await tester.pumpAndSettle();
        await before?.call();
        await expectLater(find.byType(MaterialApp), matchesGoldenFile(path));
      }

      testWidgets('menu', (tester) => shot(tester, menu(state()), '../docs/screens/workspace-menu.png'));
      testWidgets('form', (tester) => shot(tester, menu(state(), startAt: 4, worktreeStart: 'hermes'), '../docs/screens/workspace-new-worktree.png', before: () async {
            await tester.enterText(find.bySemanticsLabel('Branch'), 'feat/sms');
            await tester.pump();
            FocusManager.instance.primaryFocus?.unfocus();
            await tester.pumpAndSettle();
          }));
      testWidgets('lit row', (tester) async {
        tester.view.physicalSize = const Size(412, 915);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final made = Workspace(
          id: 'w9',
          label: 'feat-sms',
          repo: main().repo,
          linkedWorktree: true,
          path: '/home/aguxez/.herdr/worktrees/nails-development/feat-sms',
          panes: [
            Pane(id: 'w9:p1', tab: 1, kind: const ShellKind(), title: '', size: null, seen: true),
          ],
        );
        await tester.pumpWidget(_frame(HomeScreen(
          state: _state(workspace: main()).copyWith(workspaces: [main(), made]),
          settings: const Settings(),
          onOpenAgent: (_) {},
          onOpenWorkspace: (_) {},
          onAgentMenu: (_) {},
          onHomeMenu: () {},
          onSettings: () {},
          onRetry: () {},
          onPairAgain: () {},
          freshWorkspace: 'w9',
        )));
        await tester.pump(const Duration(milliseconds: 600));
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/home-new-worktree-lit.png'));
        await tester.pumpAndSettle();
      });
    });

    test('the call quotes what a shell would split', () {
      expect(worktreeCommand(main(), "it's", ''), "herdr worktree create --cwd ~/workspace/nails-development --branch 'it'\\''s' --no-focus");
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
