import 'dart:convert';

import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/goal_view.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:material_ui/material_ui.dart';

/// Long conversations as the app holds them, for the guards in `flutter test`
/// and the profile benchmark in `integration_test/`: markdown, code tiles,
/// tables, tool lines, your messages and an agent's runs, in zen and in a goal.

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _fleet = r'''{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails","linked_worktree":false,"path":"/home/aguxez/workspace/nails-development","panes":[
 {"id":"w17:p38","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working","completion_seq":12,"state_change_seq":40},"title":"Lead","size":{"cols":120,"rows":40},"seen":false,"member":{"lead":true}},
 {"id":"w17:pZ1","tab":4,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"idle","completion_seq":3,"state_change_seq":9},"title":"Worker","size":{"cols":120,"rows":40},"seen":false,"member":{"worker_of":"w17:p38"}}],
 "channel":{"id":"nails","on_hold":0,"in_play":2}}]}''';

const workspaceId = 'w17';
const zenPane = 'w17:p38';

AppState _base() {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  return reduce(state, const ConnectionEvent(Connection.live));
}

/// What an agent writes: a paragraph, a list, a code tile and a table, in a
/// mix that changes with [i] so rows differ in height.
String reply(int i) {
  final parts = <String>[
    'Reply $i: the **migration** is in `0042_reminder_at.sql`, see [the plan](https://example.com/plan/$i) and https://example.com/run/$i.',
    if (i % 3 == 0) '- first thing to check\n- second thing, with `inline code`\n- third thing',
    if (i % 4 == 0) '```sql\nALTER TABLE bookings ADD COLUMN reminder_at timestamptz;\nCREATE INDEX bookings_reminder_at ON bookings (reminder_at);\n```',
    if (i % 5 == 0) '| test | result |\n| --- | --- |\n| reminder job | pass |\n| backfill | fail $i |',
    if (i % 2 == 0) '## Next\n\n1. run the suite\n2. read the failures',
  ];
  return parts.join('\n\n');
}

/// [count] pairs of your ask and an agent's reply, a tool line after every
/// other reply.
List<Turn> zenTurns(int count, {String tag = ''}) => [
      for (var i = 0; i < count; i++) ...[
        YouTurn(text: 'ask $tag$i: what about the reminder job?', at: 1795340000 + i, answered: true),
        ToolTurn(verb: 'read', title: 'lib/jobs/reminder_$i.dart'),
        if (i % 7 == 0) NoteTurn(text: 'background job $i finished'),
        AgentTurn(text: reply(i), complete: true),
      ],
    ];

AppState zenState(List<Turn> turns, {String pane = zenPane}) => _base().copyWith(turns: {pane: turns});

Widget zenScreen(AppState state, {String pane = zenPane, ValueKey<String>? key}) => MaterialApp(
      home: Material(
        child: TerminalScreen(
          key: key ?? ValueKey(pane),
          state: state,
          paneId: pane,
          native: FakeAtNative(),
          initialView: TerminalView.zen,
          openRaw: (_) async => throw StateError('zen only'),
          onSend: (_) => true,
          onResend: (_) {},
          onDelete: (_) {},
          onAnswer: (_) {},
          onStop: () {},
          onBack: () {},
          onRetry: () {},
          onSwitch: (_) {},
        ),
      ),
    );

Map<String, Object?> _message(int id, {required bool you, required String text, int? thread}) => {
      'kind': 'message',
      'id': '$id',
      'by': you ? {'kind': 'you'} : {'kind': 'agent', 'pane': zenPane, 'profile': 'hermes'},
      'at': 1795340000 + id,
      'text': text,
      if (thread != null) 'thread': '$thread',
    };

ServerMsg _channelMsg(int from, List<Map<String, Object?>> entries) => ServerMsg.fromJson(
      jsonObject(jsonEncode({'type': 'channel', 'channel': 'nails', 'from': from, 'entries': entries})),
    );

const goalId = '9000000';

/// Entries `[from, from + count)` of a goal's thread: your reply, then two
/// messages from its lead.
List<Map<String, Object?>> goalReplies(int from, int count) => [
      for (var n = from; n < from + count; n++)
        _message(n, you: n % 3 == 0, text: n % 3 == 0 ? 'reply $n: keep the reminder job small' : reply(n), thread: int.parse(goalId)),
    ];

AppState goalState(int count) {
  final goal = {
    'kind': 'goal',
    'id': goalId,
    'by': {'kind': 'you'},
    'at': 1795340000,
    'text': 'Reminder email before each booking',
    'state': 'working',
    'tasks': 0,
    'lead': {'kind': 'agent', 'pane': zenPane, 'profile': 'hermes'},
  };
  final state = reduce(_base(), const ConnectionEvent(Connection.live));
  return reduce(state, ServerEvent(_channelMsg(0, [goal, ...goalReplies(1, count)])));
}

/// The goal's thread after [more] messages arrived at its end.
AppState goalGrew(AppState state, int more) {
  final held = state.channelById('nails')?.ordered.length ?? 0;
  return reduce(state, ServerEvent(_channelMsg(held, goalReplies(held, more))));
}

Widget goalScreen(AppState state) => MaterialApp(
      home: Material(
        child: GoalScreen(
          state: state,
          workspaceId: workspaceId,
          goalId: goalId,
          onBack: () {},
          onOpenAgent: (_) {},
          onOpenTerminal: (_) {},
          onWatch: (_) {},
          onUnwatch: (_) {},
          onPost: (_, _, {required thread, mentions = const [], media = const [], resume = false, agrees, hardline}) => true,
          onResume: (_, _) => true,
          onRetryPost: (_) {},
          onDeletePost: (_) {},
          onRetry: () {},
          pickFiles: () async => null,
          pickMedia: (_, _) async => null,
        ),
      ),
    );
