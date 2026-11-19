import 'dart:convert';

import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/pane_switcher.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["agent-terminal-host","mirror","{pane}"]}';

/// nails: a shell, codex working, claude resting; its worktree screens: hermes
/// needing you; workspace: opencode finished, a shell.
const _fleet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"nails","repo":"nails","linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[
   {"id":"w1:p0","tab":1,"kind":{"kind":"shell"},"title":"","size":null,"seen":true},
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"working","completion_seq":0,"state_change_seq":3},"title":"Fix the build","size":null,"seen":true},
   {"id":"w1:p2","tab":2,"kind":{"kind":"agent","harness":{"name":"claude"},"status":"idle","completion_seq":0,"state_change_seq":2},"title":"Devices","size":null,"seen":true}]},
 {"id":"w2","label":"screens","repo":"nails","linked_worktree":true,"path":"/home/aguxez/.herdr/worktrees/nails/screens","panes":[
   {"id":"w2:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"blocked","completion_seq":0,"state_change_seq":9},"title":"Booking copy","size":null,"seen":true}]},
 {"id":"w3","label":"workspace","repo":null,"linked_worktree":false,"path":"/home/aguxez/workspace","panes":[
   {"id":"w3:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"opencode"},"status":"done","completion_seq":7,"state_change_seq":11},"title":"Nails","size":null,"seen":false},
   {"id":"w3:p2","tab":2,"kind":{"kind":"shell"},"title":"","size":null,"seen":true}]}]}''';

AppState _state([String fleet = _fleet]) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(fleet))));
  return reduce(state, ConnectionEvent(Connection.live));
}

Widget _frame(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Material(color: AtColors.bg, child: Align(alignment: Alignment.bottomCenter, child: child)),
    );

Widget _switcher(AppState state, {bool workingOnly = false, ValueChanged<bool>? onWorkingOnly}) => _frame(PaneSwitcher(
      state: state,
      currentPaneId: 'w1:p2',
      onPick: (_) {},
      onClose: () {},
      workingOnly: workingOnly,
      onWorkingOnly: onWorkingOnly ?? (_) {},
    ));

/// The rows listed, by accessible name up to the tab.
List<String> _rows(WidgetTester tester) => [
      for (final node in tester.widgetList<Semantics>(find.byType(Semantics)))
        if (node.properties.label case final String label when RegExp(r', tab \d').hasMatch(label))
          label.split(', tab').first,
    ];

void main() {
  testWidgets('working lists only the agents at work, and is remembered', (tester) async {
    final picks = <bool>[];
    await tester.pumpWidget(_switcher(_state(), onWorkingOnly: picks.add));
    await tester.pumpAndSettle();

    expect(_rows(tester), hasLength(6));
    expect(find.text('working · 1'), findsOneWidget);
    final before = tester.getSize(find.byType(PaneSwitcher)).height;

    await tester.tap(find.text('working · 1'));
    await tester.pumpAndSettle();

    expect(picks, [true]);
    expect(_rows(tester), ['codex 01, nails, main checkout']);
    // the worktree and the project left with no row go; the sheet keeps its height
    expect(find.text('screens'), findsNothing);
    expect(find.text('workspace'), findsNothing);
    expect(tester.getSize(find.byType(PaneSwitcher)).height, before);

    await tester.tap(find.text('all'));
    await tester.pumpAndSettle();
    expect(picks, [true, false]);
    expect(_rows(tester), hasLength(6));
  });

  testWidgets('it opens on the remembered pick', (tester) async {
    await tester.pumpWidget(_switcher(_state(), workingOnly: true));
    await tester.pumpAndSettle();
    expect(_rows(tester), ['codex 01, nails, main checkout']);
  });

  testWidgets('with nobody working, working is disabled and the list shows all', (tester) async {
    final idle = _fleet.replaceAll('"status":"working"', '"status":"idle"');
    final picks = <bool>[];
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(_switcher(_state(idle), workingOnly: true, onWorkingOnly: picks.add));
    await tester.pumpAndSettle();

    expect(_rows(tester), hasLength(6));
    expect(
      tester.getSemantics(find.bySemanticsLabel('Working, 0 agents')),
      matchesSemantics(
        label: 'Working, 0 agents',
        isButton: true,
        hasEnabledState: true,
        hasCheckedState: true,
        isInMutuallyExclusiveGroup: true,
      ),
    );
    expect(
      tester.getSemantics(find.bySemanticsLabel('All panes')),
      matchesSemantics(
        label: 'All panes',
        isButton: true,
        hasEnabledState: true,
        isEnabled: true,
        hasTapAction: true,
        hasCheckedState: true,
        isChecked: true,
        isInMutuallyExclusiveGroup: true,
      ),
    );
    await tester.tap(find.text('working · 0'));
    await tester.pumpAndSettle();
    expect(picks, isEmpty);
    handle.dispose();
  });

  testWidgets('an agent whose subagents still run counts as working', (tester) async {
    final subs = _fleet.replaceFirst(
      '"title":"Devices","size":null,"seen":true}',
      '"title":"Devices","size":null,"seen":true,"subagents":2}',
    );
    final state = _state(subs);
    expect(state.paneById('w1:p2')?.shown, AgentStatus.working, reason: 'the fixture must carry the subagents');
    await tester.pumpWidget(_switcher(state, workingOnly: true));
    await tester.pumpAndSettle();
    expect(_rows(tester), ['codex 01, nails, main checkout', 'claude 01, nails, main checkout']);
  });

  test('the pick survives being stored; settings from before read as all', () {
    const settings = Settings(switcherWorking: true);
    final back = Settings.fromJson(jsonDecode(jsonEncode(settings.toJson())) as Map<String, Object?>);
    expect(back.switcherWorking, isTrue);
    expect(Settings.fromJson(const {'labels': true}).switcherWorking, isFalse);
  });
}
