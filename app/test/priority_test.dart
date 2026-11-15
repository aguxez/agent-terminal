import 'dart:convert';

import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/home.dart';
import 'package:agent_terminal/screens/pane_switcher.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/screens/workspace_drawer.dart';
import 'package:agent_terminal/screens/workspace_menu.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/derive.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["agent-terminal-host","mirror","{pane}"]}';

/// nails: codex needs you (seq 30), claude finished (12); its worktree
/// screens: codex needs you (9); workspace: opencode finished (11).
const _fleet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"nails","repo":"nails","linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"blocked","completion_seq":2,"state_change_seq":30},"title":"Fix the build","size":null,"seen":true},
   {"id":"w1:p2","tab":2,"kind":{"kind":"agent","harness":{"name":"claude"},"status":"done","completion_seq":3,"state_change_seq":12},"title":"Devices","size":null,"seen":false}]},
 {"id":"w2","label":"screens","repo":"nails","linked_worktree":true,"path":"/home/aguxez/.herdr/worktrees/nails/screens","panes":[
   {"id":"w2:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"blocked","completion_seq":0,"state_change_seq":9},"title":"Booking copy","size":null,"seen":true}]},
 {"id":"w3","label":"workspace","repo":null,"linked_worktree":false,"path":"/home/aguxez/workspace","panes":[
   {"id":"w3:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"done","completion_seq":7,"state_change_seq":11},"title":"Nails","size":null,"seen":false}]}]}''';

const _nails = '/home/aguxez/workspace/nails';
const _screens = '/home/aguxez/.herdr/worktrees/nails/screens';
const _workspace = '/home/aguxez/workspace';

AppState _state() {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  return reduce(state, ConnectionEvent(Connection.live));
}

List<String> _ids(List<Pane> queue) => [for (final pane in queue) pane.id];

Widget _frame(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Material(color: AtColors.bg, child: child),
    );

Workspace _ws(AppState state, String id) => state.workspaces.firstWhere((w) => w.id == id);

void main() {
  setUp(() => TestWidgetsFlutterBinding.ensureInitialized());

  group('ready queue with priority workspaces', () {
    test('a priority agent goes first whatever its state', () {
      // workspace's hermes only finished, and still goes before both questions
      expect(_ids(readyQueue(_state(), priority: {_workspace})), ['w3:p1', 'w2:p1', 'w1:p1', 'w1:p2']);
    });

    test('several can be marked; needs you, then finished, inside the group', () {
      expect(_ids(readyQueue(_state(), priority: {_workspace, _nails})), ['w1:p1', 'w3:p1', 'w1:p2', 'w2:p1']);
    });

    test('a worktree is marked on its own, not through its project', () {
      expect(_ids(readyQueue(_state(), priority: {_nails})), ['w1:p1', 'w1:p2', 'w2:p1', 'w3:p1']);
      expect(_ids(readyQueue(_state(), priority: {_screens})), ['w2:p1', 'w1:p1', 'w3:p1', 'w1:p2']);
    });

    test('a skipped priority agent goes to the back of the whole queue', () {
      final queue = readyQueue(_state(), priority: {_workspace}, skipped: {'w3:p1': 11});
      expect(_ids(queue), ['w2:p1', 'w1:p1', 'w1:p2', 'w3:p1']);
    });

    test('a folder from another session marks nothing', () {
      const settings = Settings(priority: {'devbox/other': [_workspace]});
      expect(settings.priorityIn('devbox', 'pi'), isEmpty);
      expect(_ids(readyQueue(_state(), priority: settings.priorityIn('devbox', 'pi'))), ['w2:p1', 'w1:p1', 'w3:p1', 'w1:p2']);
    });
  });

  group('priority settings', () {
    test('toggling marks and unmarks a folder per host and session', () {
      final marked = const Settings().togglePriority('devbox', 'pi', _nails).togglePriority('devbox', 'pi', _screens);
      expect(marked.priorityIn('devbox', 'pi'), {_nails, _screens});
      expect(marked.priorityIn('devbox', 'at-test'), isEmpty);

      final unmarked = marked.togglePriority('devbox', 'pi', _nails).togglePriority('devbox', 'pi', _screens);
      expect(unmarked.priorityIn('devbox', 'pi'), isEmpty);
      expect(unmarked.priority, isEmpty);
    });

    test('survive being stored', () {
      final settings = const Settings(labelsOn: true).togglePriority('devbox', 'pi', _nails);
      final back = Settings.fromJson(jsonDecode(jsonEncode(settings.toJson())) as Map<String, Object?>);
      expect(back.priorityIn('devbox', 'pi'), {_nails});
      expect(back.labelsOn, isTrue);
    });

    test('settings stored before priority read as none marked', () {
      expect(Settings.fromJson(const {'labels': true}).priority, isEmpty);
    });
  });

  group('the mark', () {
    testWidgets('Home: a diamond on the marked row only, never the word; Next opens it first', (tester) async {
      final handle = tester.ensureSemantics();
      final opened = <String>[];
      await tester.pumpWidget(_frame(HomeScreen(
        state: _state(),
        settings: const Settings(),
        priority: const {_workspace},
        onOpenAgent: (_) {},
        onOpenWorkspace: (_) {},
        onAgentMenu: (_) {},
        onHomeMenu: () {},
        onSettings: () {},
        onRetry: () {},
        onPairAgain: () {},
        onNext: (pane) => opened.add(pane.id),
      )));
      await tester.pumpAndSettle();

      expect(find.byType(PriorityMark), findsOneWidget);
      expect(find.ancestor(of: find.byType(PriorityMark), matching: find.byType(HoldName)), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp(r'^workspace, priority, 1 agent$')), findsOneWidget);
      expect(find.textContaining('priority'), findsNothing);
      // the foot keeps its counts
      expect(find.text('2 need you · 2 finished'), findsOneWidget);
      await tester.tap(find.text('Next'));
      expect(opened, ['w3:p1']);
      handle.dispose();
    });

    testWidgets('terminal: the next row names the priority agent with the mark', (tester) async {
      final handle = tester.ensureSemantics();
      await tester.pumpWidget(_frame(TerminalScreen(
        state: _state(),
        paneId: 'w2:p1',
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
        onNext: (_) {},
        priority: const {_workspace},
      )));
      await tester.pumpAndSettle();

      expect(find.bySemanticsLabel(RegExp(r'^Next: hermes 01, workspace, priority, finished, then 2 more$')), findsOneWidget);
      expect(find.byType(PriorityMark), findsOneWidget);
      handle.dispose();
    });

    testWidgets('switcher: the marked worktree heading carries the mark', (tester) async {
      await tester.pumpWidget(_frame(PaneSwitcher(
        state: _state(),
        currentPaneId: 'w1:p1',
        onPick: (_) {},
        onClose: () {},
        onWorkspaceMenu: (_) {},
        priority: const {_screens},
      )));
      await tester.pumpAndSettle();

      expect(find.byType(PriorityMark), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp(r'^screens, priority, workspace menu')), findsOneWidget);
    });

    testWidgets('drawer: the mark leads the folder line', (tester) async {
      final state = _state();
      await tester.pumpWidget(_frame(WorkspaceDrawer(
        state: state,
        workspace: _ws(state, 'w1'),
        onOpenTerminal: (_) {},
        priority: true,
      )));
      await tester.pumpAndSettle();

      final mark = tester.getTopLeft(find.byType(PriorityMark));
      expect(mark.dx, lessThan(tester.getTopLeft(find.text('~/workspace/nails')).dx));
    });
  });

  group('workspace menu', () {
    Widget menu(AppState state, Workspace workspace, {required bool priority, VoidCallback? onPriority}) => _frame(
          Align(
            alignment: Alignment.bottomCenter,
            child: WorkspaceMenu(
              state: state,
              workspace: workspace,
              onStart: (_) {},
              onClose: () {},
              priority: priority,
              onPriority: onPriority,
            ),
          ),
        );

    testWidgets('Priority is a switch above Close workspace and flips the mark', (tester) async {
      final handle = tester.ensureSemantics();
      final state = _state();
      var flips = 0;
      await tester.pumpWidget(menu(state, _ws(state, 'w1'), priority: false, onPriority: () => flips++));
      await tester.pumpAndSettle();

      expect(tester.getTopLeft(find.text('Priority')).dy, lessThan(tester.getTopLeft(find.text('Close workspace')).dy));
      expect(find.text('its agents go first in Next'), findsOneWidget);
      expect(tester.getSemantics(find.bySemanticsLabel(RegExp('^Priority for nails'))), matchesSemantics(
        label: 'Priority for nails, its agents go first in Next',
        hasToggledState: true,
        isToggled: false,
        hasTapAction: true,
      ));

      await tester.tap(find.text('Priority'));
      await tester.tap(find.byType(AtSwitch));
      expect(flips, 2);

      await tester.pumpWidget(menu(state, _ws(state, 'w1'), priority: true, onPriority: () {}));
      await tester.pumpAndSettle();
      expect(tester.getSemantics(find.bySemanticsLabel(RegExp('^Priority for nails'))), matchesSemantics(
        label: 'Priority for nails, its agents go first in Next',
        hasToggledState: true,
        isToggled: true,
        hasTapAction: true,
      ));
      handle.dispose();
    });

    testWidgets('without a toggle the menu has no Priority row', (tester) async {
      final state = _state();
      await tester.pumpWidget(menu(state, _ws(state, 'w1'), priority: false));
      await tester.pumpAndSettle();
      expect(find.text('Priority'), findsNothing);
    });
  });
}
