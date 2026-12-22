import 'package:redil/design/tokens.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/screens/home.dart';
import 'package:redil/screens/home_menu.dart';
import 'package:redil/state/app_state.dart';
import 'package:redil/state/derive.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/frame.dart';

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

Workspace _ws(String id, String label, String path, {bool linked = false}) => Workspace(
      id: id,
      label: label,
      repo: label,
      linkedWorktree: linked,
      path: path,
      panes: [_pane('$id:p1')],
    );

final _workspaces = [
  _ws('w1', 'datfit', '/home/aguxez/src/datfit'),
  _ws('w2', 'screens', '/home/aguxez/src/datfit/.worktrees/screens', linked: true),
  _ws('w3', 'nails', '/home/aguxez/workspace/nails-development'),
];

AppState _state({
  Connection connection = Connection.live,
  Creation? creation,
  List<Workspace>? workspaces,
}) =>
    AppState(
      connection: connection,
      host: 'devbox',
      session: 'pi',
      workspaces: workspaces ?? _workspaces,
      creation: creation,
    );

Widget _home(
  AppState state, {
  VoidCallback? onHome,
  void Function(Workspace)? onWorkspace,
  String? fresh,
}) =>
    HomeScreen(
      state: state,
      onOpenAgent: (_) {},
      onOpenWorkspace: (_) {},
      onWorkspaceMenu: onWorkspace ?? (_) {},
      onOpenQuestion: (_, _) {},
      onHomeMenu: onHome ?? () {},
      onSettings: () {},
      onRetry: () {},
      onPairAgain: () {},
      freshWorkspace: fresh,
    );

Widget _menu(AppState state, {int startAt = 1, void Function(String, String?)? onCreate}) => frame(
      Align(
        alignment: Alignment.bottomCenter,
        child: SizedBox(
          width: 412,
          child: HomeMenu(
            state: state,
            folders: recentFolders(state),
            onCreate: onCreate ?? (_, _) {},
            startAt: startAt,
          ),
        ),
      ),
    );

Offset _emptySpace(WidgetTester tester) {
  final screen = tester.getRect(find.byType(HomeScreen));
  return Offset(screen.center.dx, screen.bottom - 60);
}

Finder get _ring => find.byWidgetPredicate((w) => w is CustomPaint && w.size == const Size(44, 44));

void main() {
  group('Home before the first fleet', () {
    for (final connection in [Connection.connecting, Connection.live]) {
      testWidgets('${connection.name}: no empty-state or herdr-down copy yet, and no hold', (tester) async {
        var opened = 0;
        await tester.pumpWidget(frame(_home(_state(connection: connection, workspaces: const []), onHome: () => opened++)));
        expect(find.textContaining('No workspaces'), findsNothing);
        expect(find.textContaining('not running'), findsNothing);
        expect(find.text('[ pi ]'), findsOneWidget);
        final gesture = await tester.startGesture(_emptySpace(tester));
        await tester.pump(const Duration(milliseconds: 600));
        await gesture.up();
        await tester.pumpAndSettle();
        expect(opened, 0);
      });
    }

    testWidgets('an empty fleet shows the empty state', (tester) async {
      await tester.pumpWidget(frame(_home(AppState(
        connection: Connection.live,
        host: 'devbox',
        session: 'pi',
        fleetKnown: true,
      ))));
      expect(find.text('No workspaces in [ pi ]'), findsOneWidget);
    });
  });

  group('holding empty space on Home', () {
    testWidgets('a tap does nothing; a 450 ms hold opens the Home menu', (tester) async {
      var opened = 0;
      await tester.pumpWidget(frame(_home(_state(), onHome: () => opened++)));

      await tester.tapAt(_emptySpace(tester));
      await tester.pumpAndSettle();
      expect(opened, 0);

      final gesture = await tester.startGesture(_emptySpace(tester));
      await tester.pump(const Duration(milliseconds: 100));
      expect(_ring, findsNothing, reason: 'the ring waits 120 ms, so taps and scrolls never show it');
      await tester.pump(const Duration(milliseconds: 200));
      expect(_ring, findsOneWidget, reason: 'the ring fills under the finger while held');
      expect(opened, 0);
      await tester.pump(const Duration(milliseconds: 160));
      expect(opened, 1);
      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets('moving the finger cancels the hold', (tester) async {
      var opened = 0;
      await tester.pumpWidget(frame(_home(_state(), onHome: () => opened++)));
      final gesture = await tester.startGesture(_emptySpace(tester));
      await tester.pump(const Duration(milliseconds: 100));
      await gesture.moveBy(const Offset(0, -80));
      await tester.pump(const Duration(milliseconds: 600));
      expect(opened, 0);
      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets('a held workspace name opens its own menu, without the ring', (tester) async {
      var home = 0;
      final workspaces = <String>[];
      await tester.pumpWidget(frame(_home(_state(), onHome: () => home++, onWorkspace: (w) => workspaces.add(w.id))));
      final gesture = await tester.startGesture(tester.getCenter(find.text('nails')));
      await tester.pump(const Duration(milliseconds: 300));
      expect(_ring, findsNothing);
      await tester.pump(const Duration(milliseconds: 200));
      expect(workspaces, ['w3']);
      expect(home, 0);
      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets('the rest of a workspace row holds for its menu too, not the Home menu', (tester) async {
      var home = 0;
      final workspaces = <String>[];
      await tester.pumpWidget(frame(_home(_state(), onHome: () => home++, onWorkspace: (w) => workspaces.add(w.id))));
      final row = tester.getRect(find.ancestor(of: find.text('nails'), matching: find.byType(HoldRow)));
      for (final at in [Offset(row.center.dx, tester.getCenter(find.text('nails')).dy), row.topLeft + const Offset(3, 3)]) {
        final gesture = await tester.startGesture(at);
        await tester.pump(const Duration(milliseconds: 300));
        expect(_ring, findsNothing);
        final pressed = tester.widget<AnimatedScale>(
          find.descendant(of: find.ancestor(of: find.text('nails'), matching: find.byType(HoldRow)), matching: find.byType(AnimatedScale)).first,
        );
        expect(pressed.scale, 0.97, reason: 'the row presses in while held');
        await tester.pump(const Duration(milliseconds: 200));
        await gesture.up();
        await tester.pumpAndSettle();
      }
      expect(workspaces, ['w3', 'w3']);
      expect(home, 0);
    });

    testWidgets('screen readers get a Home menu action', (tester) async {
      final handle = tester.ensureSemantics();
      var opened = 0;
      await tester.pumpWidget(frame(_home(_state(), onHome: () => opened++)));
      final node = tester.getSemantics(find.byType(HoldSpace));
      final action = node.getSemanticsData().customSemanticsActionIds!.single;
      node.owner!.performAction(
        node.id,
        SemanticsAction.customAction,
        action,
      );
      expect(opened, 1);
      handle.dispose();
    });

    testWidgets('with no session to reach, holding does nothing', (tester) async {
      var opened = 0;
      await tester.pumpWidget(frame(_home(
        _state(connection: Connection.offline, workspaces: const []),
        onHome: () => opened++,
      )));
      final gesture = await tester.startGesture(_emptySpace(tester));
      await tester.pump(const Duration(milliseconds: 600));
      expect(opened, 0);
      await gesture.up();
    });

    testWidgets('the new row lights up across its width, its name goes to ink, and both settle', (tester) async {
      await tester.pumpWidget(frame(_home(_state(), fresh: 'w3')));
      final light = find.descendant(of: find.byType(RowLight), matching: find.byType(ColoredBox)).first;
      Color band() => tester.widget<ColoredBox>(light).color;
      Color? name() => tester
          .widget<Text>(find.descendant(of: find.byType(RowLight), matching: find.byType(Text)).first)
          .style
          ?.color;
      await tester.pump();
      expect(band().a, 0, reason: 'the sheet goes first');
      expect(name(), AtColors.mu, reason: 'a new row has no agents, so its name is quiet');
      await tester.pump(const Duration(milliseconds: 600));
      expect(band().a, 1, reason: 'lit and holding');
      expect(band().withValues(alpha: 1), AtColors.tile, reason: 'the selected-row surface, not a new colour');
      expect(name(), AtColors.ink);
      final row = tester.getRect(find.byType(RowLight));
      expect(tester.getRect(light).width, row.width, reason: 'the whole row, not a box around the name');
      await tester.pumpAndSettle();
      expect(band().a, 0);
      expect(name(), AtColors.mu);
    });

    testWidgets("a new worktree's light reaches past its project's hairline to the screen's edge", (tester) async {
      // A phone: at 800 wide the window is medium and the edge is the column's (decision BD).
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(frame(_home(_state(), fresh: 'w2')));
      await tester.pump(const Duration(milliseconds: 600));
      final light = find.descendant(of: find.byType(RowLight), matching: find.byType(ColoredBox)).first;
      final screen = tester.getRect(find.byType(HomeScreen));
      final lit = tester.getRect(light);
      expect(tester.getRect(find.byType(RowLight)).left, greaterThan(screen.left), reason: 'the worktree row is indented');
      expect(lit.left, lessThan(tester.getRect(find.byType(RowLight)).left));
      expect(lit.left, screen.left + 13);
      expect(lit.right, screen.right - 13);
      await tester.pumpAndSettle();
    });
  });

  group('the Home menu', () {
    testWidgets('one row, New workspace, leads to the form with the folder focused', (tester) async {
      await tester.pumpWidget(_menu(_state()));
      await tester.pumpAndSettle();
      expect(find.text('// devbox [ pi ]'), findsOneWidget);
      await tester.tap(find.text('New workspace'));
      await tester.pumpAndSettle();

      final folder = tester.widget<TextField>(find.byType(TextField).first);
      expect(folder.controller!.text, '~/');
      expect(folder.focusNode!.hasFocus, isTrue);
      expect(find.text('// herdr workspace create --cwd ~/ --no-focus'), findsOneWidget);
    });

    testWidgets('recent folders are main checkouts, as chips that fill the folder', (tester) async {
      await tester.pumpWidget(_menu(_state(), startAt: 2));
      await tester.pumpAndSettle();
      expect(find.text('datfit'), findsOneWidget);
      expect(find.text('nails-development'), findsOneWidget);
      expect(find.text('screens'), findsNothing, reason: 'linked worktrees are not offered');

      await tester.tap(find.text('nails-development'));
      await tester.pump();
      expect(tester.widget<TextField>(find.byType(TextField).first).controller!.text, '~/workspace/nails-development');
      expect(
        find.text('// herdr workspace create --cwd ~/workspace/nails-development --no-focus'),
        findsOneWidget,
      );
    });

    testWidgets('Create sends the folder and the name; an empty name is herdr\'s own', (tester) async {
      final sent = <(String, String?)>[];
      await tester.pumpWidget(_menu(_state(), startAt: 2, onCreate: (c, l) => sent.add((c, l))));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '~/workspace/agent-lab');
      await tester.pump();
      expect(tester.widget<TextField>(find.byType(TextField).last).decoration!.hintText, 'agent-lab');
      await tester.tap(find.text('Create workspace'));
      await tester.enterText(find.byType(TextField).last, 'lab');
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pump();
      expect(sent, [('~/workspace/agent-lab', null), ('~/workspace/agent-lab', 'lab')]);
      expect(find.text('// herdr workspace create --cwd ~/workspace/agent-lab --label lab --no-focus'), findsOneWidget);
    });

    testWidgets('an empty folder cannot be sent', (tester) async {
      var sent = 0;
      await tester.pumpWidget(_menu(_state(), startAt: 2, onCreate: (_, _) => sent++));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField).first, '  ');
      await tester.pump();
      await tester.tap(find.text('Create workspace'));
      expect(sent, 0);
    });

    testWidgets('while the host works the form is locked and says so', (tester) async {
      await tester.pumpWidget(_menu(_state(creation: const CreateSent(request: 1)), startAt: 2));
      await tester.pumpAndSettle();
      expect(find.text('Creating …'), findsOneWidget);
      expect(tester.widget<TextField>(find.byType(TextField).first).enabled, isFalse);
    });

    testWidgets("a refusal shows the host's reason", (tester) async {
      await tester.pumpWidget(_menu(
        _state(creation: const CreateRefused(reason: 'no folder ~/workspace/nail-development on devbox')),
        startAt: 2,
      ));
      await tester.pumpAndSettle();
      expect(find.text("// the workspace wasn't created"), findsOneWidget);
      expect(find.text('no folder ~/workspace/nail-development on devbox'), findsOneWidget);
      expect(find.text('Create workspace'), findsOneWidget, reason: 'it can be tried again');
    });

    testWidgets('offline, the form is disabled and says why', (tester) async {
      await tester.pumpWidget(_menu(_state(connection: Connection.offline), startAt: 2));
      await tester.pumpAndSettle();
      expect(find.text('// devbox is offline, so nothing can start'), findsOneWidget);
      expect(tester.widget<TextField>(find.byType(TextField).first).enabled, isFalse);
    });

    testWidgets('done closes the sheet with the new workspace', (tester) async {
      final creation = ValueNotifier<Creation?>(null);
      addTearDown(creation.dispose);
      String? result;
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => Material(
            color: AtColors.bg,
            child: GestureDetector(
              key: const ValueKey('open'),
              behavior: HitTestBehavior.opaque,
              onTap: () async {
                result = await showModalBottomSheet<String>(
                  context: context,
                  backgroundColor: const Color(0x00000000),
                  isScrollControlled: true,
                  builder: (_) => ValueListenableBuilder<Creation?>(
                    valueListenable: creation,
                    builder: (_, value, _) => HomeMenu(
                      state: _state(creation: value),
                      folders: const [],
                      onCreate: (_, _) {},
                      startAt: 2,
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
      creation.value = const CreateSent(request: 1);
      await tester.pump();
      creation.value = const CreateDone(workspace: 'w9');
      await tester.pumpAndSettle();
      expect(find.byType(HomeMenu), findsNothing);
      expect(result, 'w9');
    });

    testWidgets('startAt 2 closes the sheet on back tap instead of switching to level 1', (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => Material(
            color: AtColors.bg,
            child: GestureDetector(
              key: const ValueKey('open'),
              behavior: HitTestBehavior.opaque,
              onTap: () => showModalBottomSheet<String>(
                context: context,
                backgroundColor: const Color(0x00000000),
                isScrollControlled: true,
                builder: (_) => HomeMenu(
                  state: _state(),
                  folders: const [],
                  onCreate: (_, _) {},
                  startAt: 2,
                ),
              ),
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ));
      await tester.tap(find.byKey(const ValueKey('open')));
      await tester.pumpAndSettle();
      expect(find.byType(HomeMenu), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Close'));
      await tester.pumpAndSettle();
      expect(find.byType(HomeMenu), findsNothing);
    });

    testWidgets('startAt 2 does not close while CreateSent', (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => Material(
            color: AtColors.bg,
            child: GestureDetector(
              key: const ValueKey('open'),
              behavior: HitTestBehavior.opaque,
              onTap: () => showModalBottomSheet<String>(
                context: context,
                backgroundColor: const Color(0x00000000),
                isScrollControlled: true,
                builder: (_) => HomeMenu(
                  state: _state(creation: const CreateSent(request: 1)),
                  folders: const [],
                  onCreate: (_, _) {},
                  startAt: 2,
                ),
              ),
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ));
      await tester.tap(find.byKey(const ValueKey('open')));
      await tester.pumpAndSettle();
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(HomeMenu), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Close'));
      await tester.pumpAndSettle();
      expect(find.byType(HomeMenu), findsOneWidget);
    });
  });

  group('create state', () {
    const sent = CreateSent(request: 3);

    test('only the answer to this request counts', () {
      final state = _state(creation: sent);
      expect(reduce(state, const ServerEvent(WorkspaceCreatedMsg(request: 2, workspace: 'w9'))).creation, same(sent));
      expect(
        reduce(state, const ServerEvent(WorkspaceCreatedMsg(request: 3, workspace: 'w9'))).creation,
        isA<CreateDone>().having((d) => d.workspace, 'workspace', 'w9'),
      );
      expect(
        reduce(state, const ServerEvent(CreateWorkspaceFailedMsg(request: 3, reason: 'nope'))).creation,
        isA<CreateRefused>().having((r) => r.reason, 'reason', 'nope'),
      );
    });

    test('a dropped connection ends a create in flight', () {
      final next = reduce(_state(creation: sent), const ConnectionEvent(Connection.reconnecting));
      expect(next.creation, isA<CreateRefused>().having((r) => r.reason, 'reason', 'the connection dropped'));
      expect(canCreateWorkspace(next), isFalse);
    });

    test('one at a time, and only live', () {
      expect(canCreateWorkspace(_state()), isTrue);
      expect(canCreateWorkspace(_state(creation: sent)), isFalse);
      expect(canCreateWorkspace(_state(connection: Connection.offline)), isFalse);
    });

    test('the command line quotes what a shell would split', () {
      expect(createCommand('~/a b', ''), "herdr workspace create --cwd '~/a b' --no-focus");
      expect(createCommand('', 'x'), 'herdr workspace create --cwd <folder> --label x --no-focus');
      expect(folderName('~/workspace/agent-lab/'), 'agent-lab');
    });
  });

  group('review screenshots', () {
    Future<void> shot(WidgetTester tester, Widget child, String path) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(child);
      await tester.pumpAndSettle();
      await expectLater(find.byType(MaterialApp), matchesGoldenFile(path));
    }

    testWidgets('menu', (tester) => shot(tester, _menu(_state()), 'home-menu.png'));
    testWidgets('form', (tester) => shot(tester, _menu(_state(), startAt: 2), 'home-new-workspace.png'));
    testWidgets('refused', (tester) => shot(
          tester,
          _menu(_state(creation: const CreateRefused(reason: 'no folder ~/workspace/nail-development on devbox')), startAt: 2),
          'home-new-workspace-failed.png',
        ));
  });

  testWidgets('a worker the lead just started lights its workspace row once, and nothing moves', (tester) async {
    final state = _state().copyWith(joined: {'w3:p1': DateTime.now()});
    await tester.pumpWidget(frame(_home(state)));
    Finder lit(String workspace) => find.byWidgetPredicate(
          (w) => w is RowLight && w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('join-$workspace-'),
        );
    expect(lit('w3'), findsOneWidget);
    expect(tester.widget<RowLight>(lit('w3')).reveal, isFalse, reason: 'the row is on screen and keeps its place');
    expect(lit('w1'), findsNothing);
    await tester.pump(const Duration(milliseconds: 2100));
  });

}
