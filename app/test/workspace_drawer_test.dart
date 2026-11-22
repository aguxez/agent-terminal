import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/workspace_drawer.dart';
import 'package:agent_terminal/state/app_state.dart';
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

WorkspaceDrawer _drawer(AppState state, List<String> opened) => WorkspaceDrawer(
      state: state,
      workspace: state.workspaceById('w1')!,
      onOpenTerminal: (p) => opened.add(p.id),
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
Widget _modal(AppState state, List<String> opened) => MaterialApp(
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
                builder: (_) => _drawer(state, opened),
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
    await tester.pumpWidget(_frame(_drawer(_state(), [])));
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

  testWidgets('an agent whose subagents still run reads working, not finished', (tester) async {
    var state = _state();
    for (final (revision, status, subagents) in [(4, 'done', 6), (5, 'idle', 1)]) {
      state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(
          '{"type":"changed","revision":$revision,"workspace":"w1","pane":{"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"$status","completion_seq":2,"state_change_seq":4},"title":"Booking copy","size":null,"seen":false,"subagents":$subagents}}'))));
      await tester.pumpWidget(_frame(_drawer(state, [])));
      await tester.pumpAndSettle();
      expect(_row('hermes 01, tab 1, Booking copy, working, ${subagents == 1 ? '1 subagent' : '$subagents subagents'}'),
          findsOneWidget, reason: '$status with subagents');
    }
    expect(find.text('finished'), findsNothing);

    state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(
        r'{"type":"changed","revision":6,"workspace":"w1","pane":{"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"done","completion_seq":2,"state_change_seq":4},"title":"Booking copy","size":null,"seen":false}}'))));
    await tester.pumpWidget(_frame(_drawer(state, [])));
    await tester.pumpAndSettle();
    expect(_row('hermes 01, tab 1, Booking copy, finished'), findsOneWidget, reason: 'finished once the last subagent ends');
  });

  testWidgets('a row opens its terminal straight away, agent or shell', (tester) async {
    final opened = <String>[];
    await tester.pumpWidget(_frame(_drawer(_state(), opened)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('hermes 03'));
    await tester.pumpAndSettle();
    expect(opened, ['w1:p3'], reason: 'even when it needs you: the terminal shows the question');
    expect(find.text('Open terminal'), findsNothing, reason: 'no agent sheet in between');

    await tester.tap(find.text('hermes 01'));
    await tester.tap(find.text('shell'));
    expect(opened, ['w1:p3', 'w1:p1', 'w1:p4']);
  });

  testWidgets('holding an agent row opens its options, as holding its tile on Home does', (tester) async {
    final opened = <String>[], held = <String>[];
    await tester.pumpWidget(_frame(WorkspaceDrawer(
      state: _state(),
      workspace: _state().workspaceById('w1')!,
      onOpenTerminal: (p) => opened.add(p.id),
      onAgentMenu: (p) => held.add(p.id),
    )));
    await tester.pumpAndSettle();

    await tester.longPress(find.text('hermes 02'));
    await tester.pumpAndSettle();
    expect(held, ['w1:p2']);
    expect(opened, isEmpty, reason: 'the release that ends a hold is not a tap');

    await tester.longPress(find.text('shell'));
    await tester.pumpAndSettle();
    expect(held, ['w1:p2'], reason: 'a shell has no options');
  });

  testWidgets('Back closes the drawer', (tester) async {
    await tester.pumpWidget(_modal(_state(), []));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byType(WorkspaceDrawer), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(WorkspaceDrawer), findsNothing);
  });

  testWidgets('a tap outside closes the drawer', (tester) async {
    final opened = <String>[];
    await tester.pumpWidget(_modal(_state(), opened));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(200, 40));
    await tester.pumpAndSettle();
    expect(find.byType(WorkspaceDrawer), findsNothing);
    expect(opened, isEmpty);
  });

  testWidgets('offline: last seen per agent, hollow dots, and one line under the list', (tester) async {
    await tester.pumpWidget(_frame(_drawer(_state(connection: Connection.offline), [])));
    await tester.pumpAndSettle();
    expect(find.text('last seen needs you'), findsOneWidget);
    expect(find.text('last seen resting'), findsOneWidget);
    expect(find.text('2 subagents'), findsNothing, reason: 'nothing may claim to be running');
    expect(find.text('// devbox is offline, so this is the last snapshot'), findsOneWidget);

    await tester.pumpWidget(_frame(_drawer(_state(connection: Connection.reconnecting), [])));
    await tester.pumpAndSettle();
    expect(find.text('// reconnecting to devbox'), findsOneWidget);
  });

  testWidgets('a worker the lead just started lights its drawer row once', (tester) async {
    final state = _state().copyWith(joined: {'w1:p2': DateTime.now()});
    await tester.pumpWidget(_frame(_drawer(state, [])));
    Finder lit(String pane) => find.byWidgetPredicate(
          (w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('join-$pane-'),
        );
    expect(lit('w1:p2'), findsOneWidget);
    expect(lit('w1:p1'), findsNothing, reason: 'an agent that was there from the start takes no light');
    await tester.pump(const Duration(milliseconds: 2100));
  });

}
