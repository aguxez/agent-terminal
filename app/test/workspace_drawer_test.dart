import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/agent_sheet.dart';
import 'package:agent_terminal/screens/menu_parts.dart';
import 'package:agent_terminal/screens/workspace_drawer.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["agent-terminal-host","mirror","{pane}"]}';

/// nails: three hermes (one resting, one working with subagents, one waiting on an approval) and a shell.
const _fleet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"nails","repo":"nails","linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"idle","completion_seq":1,"state_change_seq":1},"title":"Booking copy","size":null,"seen":true},
   {"id":"w1:p2","tab":2,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working","completion_seq":0,"state_change_seq":2},"title":"Fix the build","size":null,"seen":true,"subagents":2},
   {"id":"w1:p3","tab":4,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"blocked","completion_seq":0,"state_change_seq":3},"title":"Deploy the web app","size":null,"seen":true},
   {"id":"w1:p4","tab":3,"kind":{"kind":"shell"},"title":"","size":null,"seen":true}]}]}''';

const _asked =
    r'''{"type":"asked","pane":"w1:p3","episode":3,"text":"Run this command?","kind":{"kind":"approve","command":"pnpm --filter web build"}}''';

AppState _state({Connection connection = Connection.live}) {
  var state = const AppState();
  for (final line in [_welcome, _fleet, _asked]) {
    state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(line))));
  }
  return reduce(state, ConnectionEvent(connection));
}

final class _Calls {
  final picked = <String>[];
  var left = 0;
  final answered = <(String, Answer)>[];
  final opened = <String>[];
}

WorkspaceDrawer _drawer(AppState state, _Calls calls) => WorkspaceDrawer(
      state: state,
      workspace: state.workspaceById('w1')!,
      onPick: (p) => calls.picked.add(p.id),
      onLeave: () => calls.left++,
      onAnswer: (p, a) => calls.answered.add((p.id, a)),
      onOpenTerminal: (p) => calls.opened.add(p.id),
    );

Widget _frame(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Material(
        color: AtColors.bg,
        child: Align(alignment: Alignment.bottomCenter, child: SizedBox(width: 412, child: child)),
      ),
    );

/// The drawer as the app opens it: a modal sheet over a page, so Back is real.
Widget _modal(AppState state, _Calls calls) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Builder(
        builder: (context) => Material(
          color: AtColors.bg,
          child: Center(
            child: GestureDetector(
              onTap: () => showModalBottomSheet<void>(
                context: context,
                isScrollControlled: true,
                backgroundColor: const Color(0x00000000),
                builder: (_) => _drawer(state, calls),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );

Finder _row(String label) => find.bySemanticsLabel(RegExp('^${RegExp.escape(label)}'));

void main() {
  setUp(() => TestWidgetsFlutterBinding.ensureInitialized());

  testWidgets('names every agent, needs-you first, then the shells', (tester) async {
    await tester.pumpWidget(_frame(_drawer(_state(), _Calls())));
    await tester.pumpAndSettle();

    expect(find.text('~/workspace/nails'), findsNWidgets(2), reason: 'over the list, and as the shell\'s folder');
    expect(find.text('3 agents · 1 shell'), findsOneWidget);
    final names = ['hermes 03', 'hermes 02', 'hermes 01', 'shell'];
    final tops = [for (final n in names) tester.getTopLeft(find.text(n)).dy];
    expect(tops, [...tops]..sort(), reason: 'needs you, working, resting, then shells');
    expect(find.text('tab 4'), findsOneWidget);
    expect(find.text('Deploy the web app'), findsOneWidget);
    expect(find.text('needs you'), findsOneWidget);
    expect(find.text('2 subagents'), findsOneWidget);
    expect(_row('hermes 03, tab 4, Deploy the web app, needs you'), findsOneWidget);
    expect(_row('hermes 02, tab 2, Fix the build, working, 2 subagents'), findsOneWidget);
    expect(_row('shell, tab 3, ~/workspace/nails'), findsOneWidget);
  });

  testWidgets('a row opens its agent in place; ‹ comes back to the drawer', (tester) async {
    final calls = _Calls();
    await tester.pumpWidget(_frame(_drawer(_state(), calls)));
    await tester.pumpAndSettle();
    final list = tester.getSize(find.byType(WorkspaceDrawer)).height;

    await tester.tap(find.text('hermes 03'));
    await tester.pump();
    expect(calls.picked, ['w1:p3']);
    expect(find.byType(AgentSheetBody), findsOneWidget);
    expect(find.text('Run this command?'), findsOneWidget);
    expect(find.byType(BlurIn), findsOneWidget, reason: 'the sheet comes in from a blur');
    await tester.pump(const Duration(milliseconds: 80));
    final mid = tester.getSize(find.byType(WorkspaceDrawer)).height;
    await tester.pumpAndSettle();
    final sheet = tester.getSize(find.byType(WorkspaceDrawer)).height;
    expect(sheet, isNot(list));
    expect((mid - list).abs() < (sheet - list).abs() && mid != list, isTrue,
        reason: 'the top edge settles to the new height instead of jumping: $list → $mid → $sheet');

    await tester.tap(find.bySemanticsLabel('Back to nails'));
    await tester.pumpAndSettle();
    expect(calls.left, 1);
    expect(find.byType(AgentSheetBody), findsNothing);
    expect(find.text('3 agents · 1 shell'), findsOneWidget);
  });

  testWidgets('answering from the sheet returns to the drawer', (tester) async {
    final calls = _Calls();
    await tester.pumpWidget(_frame(_drawer(_state(), calls)));
    await tester.tap(find.text('hermes 03'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Allow'));
    await tester.pumpAndSettle();
    expect(calls.answered.map((c) => c.$1), ['w1:p3']);
    expect(calls.left, 1);
    expect(find.byType(AgentSheetBody), findsNothing);
  });

  testWidgets('Open terminal, and a shell row, hand the pane to the app', (tester) async {
    final calls = _Calls();
    await tester.pumpWidget(_frame(_drawer(_state(), calls)));
    await tester.tap(find.text('shell'));
    await tester.pumpAndSettle();
    expect(calls.opened, ['w1:p4']);
    expect(calls.picked, isEmpty, reason: 'a shell has no sheet; it opens raw');

    await tester.tap(find.text('hermes 02'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open terminal'));
    expect(calls.opened, ['w1:p4', 'w1:p2']);
  });

  testWidgets('Back on an agent returns to the drawer; Back on the drawer closes it', (tester) async {
    final calls = _Calls();
    await tester.pumpWidget(_modal(_state(), calls));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('hermes 01'));
    await tester.pumpAndSettle();
    expect(find.byType(AgentSheetBody), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(WorkspaceDrawer), findsOneWidget);
    expect(find.byType(AgentSheetBody), findsNothing);
    expect(calls.left, 1);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(WorkspaceDrawer), findsNothing);
  });

  testWidgets('Escape steps back like Back', (tester) async {
    await tester.pumpWidget(_modal(_state(), _Calls()));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('hermes 01'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(WorkspaceDrawer), findsOneWidget);
    expect(find.byType(AgentSheetBody), findsNothing);
  });

  testWidgets('a tap outside closes the drawer from its agent sheet too', (tester) async {
    await tester.pumpWidget(_modal(_state(), _Calls()));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('hermes 01'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(200, 40));
    await tester.pumpAndSettle();
    expect(find.byType(WorkspaceDrawer), findsNothing);
  });

  testWidgets('dragging the sheet down closes everything, not just the agent', (tester) async {
    await tester.pumpWidget(_modal(_state(), _Calls()));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('hermes 01'));
    await tester.pumpAndSettle();
    await tester.fling(find.text('Open terminal'), const Offset(0, 300), 1500);
    await tester.pumpAndSettle();
    expect(find.byType(WorkspaceDrawer), findsNothing);
  });

  testWidgets('offline: last seen per agent, hollow dots, and one line under the list', (tester) async {
    await tester.pumpWidget(_frame(_drawer(_state(connection: Connection.offline), _Calls())));
    await tester.pumpAndSettle();
    expect(find.text('last seen needs you'), findsOneWidget);
    expect(find.text('last seen resting'), findsOneWidget);
    expect(find.text('2 subagents'), findsNothing, reason: 'nothing may claim to be running');
    expect(find.text('// devbox is offline, so this is the last snapshot'), findsOneWidget);

    await tester.pumpWidget(_frame(_drawer(_state(connection: Connection.reconnecting), _Calls())));
    await tester.pumpAndSettle();
    expect(find.text('// reconnecting to devbox'), findsOneWidget);
  });

  testWidgets('reduced motion swaps without the blur or the settle', (tester) async {
    await tester.pumpWidget(MediaQuery(
      data: const MediaQueryData(disableAnimations: true),
      child: _frame(_drawer(_state(), _Calls())),
    ));
    await tester.tap(find.text('hermes 03'));
    await tester.pump();
    expect(find.byType(ImageFiltered), findsNothing);
    final now = tester.getSize(find.byType(WorkspaceDrawer)).height;
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(WorkspaceDrawer)).height, now);
  });
}
