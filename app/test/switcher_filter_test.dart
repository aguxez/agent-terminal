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
/// needing you; workspace: opencode finished, a shell; app: hermes resting.
const _fleet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"nails","repo":"nails","linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[
   {"id":"w1:p0","tab":1,"kind":{"kind":"shell"},"title":"","size":null,"seen":true},
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"working","completion_seq":0,"state_change_seq":3},"title":"Fix the build","size":null,"seen":true},
   {"id":"w1:p2","tab":2,"kind":{"kind":"agent","harness":{"name":"claude"},"status":"idle","completion_seq":0,"state_change_seq":2},"title":"Devices","size":null,"seen":true}]},
 {"id":"w2","label":"screens","repo":"nails","linked_worktree":true,"path":"/home/aguxez/.herdr/worktrees/nails/screens","panes":[
   {"id":"w2:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"blocked","completion_seq":0,"state_change_seq":9},"title":"Booking copy","size":null,"seen":true}]},
 {"id":"w3","label":"workspace","repo":null,"linked_worktree":false,"path":"/home/aguxez/workspace","panes":[
   {"id":"w3:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"opencode"},"status":"done","completion_seq":7,"state_change_seq":11},"title":"Nails","size":null,"seen":false},
   {"id":"w3:p2","tab":2,"kind":{"kind":"shell"},"title":"","size":null,"seen":true}]},
 {"id":"w4","label":"app","repo":null,"linked_worktree":false,"path":"/home/aguxez/workspace/app","panes":[
   {"id":"w4:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"idle","completion_seq":0,"state_change_seq":1},"title":"Icons","size":null,"seen":true}]}]}''';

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

Widget _switcher(AppState state, {bool activeOnly = false, ValueChanged<bool>? onActiveOnly}) => _frame(PaneSwitcher(
      state: state,
      currentPaneId: 'w1:p2',
      onPick: (_) {},
      onClose: () {},
      activeOnly: activeOnly,
      onActiveOnly: onActiveOnly ?? (_) {},
    ));

/// The rows listed, by accessible name up to the tab.
List<String> _rows(WidgetTester tester) => [
      for (final node in tester.widgetList<Semantics>(find.byType(Semantics)))
        if (node.properties.label case final String label when RegExp(r', tab \d').hasMatch(label))
          label.split(', tab').first,
    ];

const _active = [
  'codex 01, nails, main checkout',
  'hermes 01, screens worktree of nails',
  'opencode 01, workspace, main checkout',
];

void main() {
  testWidgets('active hides resting agents and shells, and is remembered', (tester) async {
    final picks = <bool>[];
    await tester.pumpWidget(_switcher(_state(), onActiveOnly: picks.add));
    await tester.pumpAndSettle();

    expect(_rows(tester), hasLength(7));
    expect(find.text('active · 3'), findsOneWidget);
    final before = tester.getSize(find.byType(PaneSwitcher)).height;

    await tester.tap(find.text('active · 3'));
    await tester.pumpAndSettle();

    expect(picks, [true]);
    // working, needs you and finished stay; the project left with no row goes
    expect(_rows(tester), _active);
    expect(find.text('app'), findsNothing);
    expect(tester.getSize(find.byType(PaneSwitcher)).height, before);

    await tester.tap(find.text('all'));
    await tester.pumpAndSettle();
    expect(picks, [true, false]);
    expect(_rows(tester), hasLength(7));
  });

  testWidgets('it opens on the remembered pick', (tester) async {
    await tester.pumpWidget(_switcher(_state(), activeOnly: true));
    await tester.pumpAndSettle();
    expect(_rows(tester), _active);
  });

  testWidgets('with every agent resting, active is disabled and the list shows all', (tester) async {
    final idle = _fleet.replaceAll(RegExp(r'"status":"(working|blocked|done)"'), '"status":"idle"');
    final picks = <bool>[];
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(_switcher(_state(idle), activeOnly: true, onActiveOnly: picks.add));
    await tester.pumpAndSettle();

    expect(_rows(tester), hasLength(7));
    expect(
      tester.getSemantics(find.bySemanticsLabel('Active, 0 agents')),
      matchesSemantics(
        label: 'Active, 0 agents',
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
    await tester.tap(find.text('active · 0'));
    await tester.pumpAndSettle();
    expect(picks, isEmpty);
    handle.dispose();
  });

  testWidgets('a resting agent whose subagents still run counts as active', (tester) async {
    final subs = _fleet.replaceFirst(
      '"title":"Devices","size":null,"seen":true}',
      '"title":"Devices","size":null,"seen":true,"subagents":2}',
    );
    final state = _state(subs);
    expect(state.paneById('w1:p2')?.shown, AgentStatus.working, reason: 'the fixture must carry the subagents');
    await tester.pumpWidget(_switcher(state, activeOnly: true));
    await tester.pumpAndSettle();
    expect(_rows(tester), [_active[0], 'claude 01, nails, main checkout', ..._active.skip(1)]);
  });

  test('the pick survives being stored; settings from before read as all', () {
    const settings = Settings(switcherActive: true);
    final back = Settings.fromJson(jsonDecode(jsonEncode(settings.toJson())) as Map<String, Object?>);
    expect(back.switcherActive, isTrue);
    expect(Settings.fromJson(const {'labels': true}).switcherActive, isFalse);
  });
}
