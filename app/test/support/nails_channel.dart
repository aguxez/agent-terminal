import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/channel.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const nailsWelcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

String nailsPane(String id, int tab, String harness, String status, String member) =>
    '{"id":"$id","tab":$tab,"kind":{"kind":"agent","harness":{"name":"$harness"},"status":"$status",'
    '"completion_seq":1,"state_change_seq":1},"title":"","size":{"cols":120,"rows":40},'
    '"seen":false,"member":$member}';

/// nails as `app/channel.html?state=goals` draws it: three goals run, each
/// with its own lead (hermes 01, 02, 03), and hermes 02's two workers.
final nailsFleet = '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails-development","panes":['
    '${nailsPane('w17:p38', 1, 'hermes', 'working', '{"lead":true}')},'
    '${nailsPane('w17:p3G', 2, 'hermes', 'working', '{"lead":true}')},'
    '${nailsPane('w17:p3S', 3, 'hermes', 'blocked', '{"lead":true}')},'
    '${nailsPane('w17:pZ1', 4, 'codex', 'working', '{"worker_of":"w17:p3G"}')},'
    '${nailsPane('w17:pZ2', 5, 'claude', 'working', '{"worker_of":"w17:p3G"}')}'
    '],"channel":{"id":"nails","on_hold":1,"in_play":3}}]}';

const nailsYou = '{"kind":"you"}';
String nailsAgent(String pane, String profile) => '{"kind":"agent","pane":"$pane","profile":"$profile"}';

String nailsGoal(String id, int at, String text, String state,
        {int tasks = 0, String? lead, int? waiting, String? closed, String? result}) =>
    '{"kind":"goal","id":"$id","by":$nailsYou,"at":$at,"text":"$text","state":"$state",'
    '${lead == null ? '' : '"lead":$lead,'}"tasks":$tasks'
    '${waiting == null ? '' : ',"waiting":$waiting'}'
    '${closed == null ? '' : ',"closed":$closed'}'
    '${result == null ? '' : ',"result":"$result"'}}';

String nailsTask(String id, int at, String title, String state, {String? holder, String goal = '23'}) =>
    '{"kind":"task","id":"$id","by":${nailsAgent('w17:p3G', 'hermes-2')},"at":$at,"title":"$title","state":"$state"'
    '${holder == null ? '' : ',"holder":$holder'},"goal":"$goal"}';

String nailsSaid(String id, int at, String pane, String profile, String thread, String text) =>
    '{"kind":"message","id":"$id","by":${nailsAgent(pane, profile)},"at":$at,"thread":"$thread","text":"$text"}';

const nailsPlan = "Four tasks: the migration, the job, its tests and the review. codex 01 takes #25, claude 01 #26.";
const nailsUpdate = 'Job scheduled with the existing queue; writing the template now.';

/// The goals frame, and #23's own tasks and replies, which the channel's log
/// leaves to the goal's thread.
final nailsGoals = [
  nailsGoal('19', 1795340000, 'Review the deploy notes before Friday.', 'done',
      tasks: 1, lead: nailsAgent('w17:p9', 'hermes-9'), closed: '{"by":"lead","name":"hermes 03"}'),
  nailsGoal('22', 1795340060, 'Widen the window to 48 h for bookings made late.', 'blocked',
      tasks: 1, lead: nailsAgent('w17:p3S', 'hermes-3')),
  nailsGoal('23', 1795340120, 'Reminder email before each booking\\nAdd a reminder email 24 hours before each booking starts.',
      'working', tasks: 4, lead: nailsAgent('w17:p3G', 'hermes-2')),
  '{"kind":"host","at":1795340130,"did":{"kind":"started","lead":"w17:p3G","workers":["w17:pZ1","w17:pZ2"]}}',
  nailsSaid('30', 1795340140, 'w17:p3G', 'hermes-2', '23', nailsPlan),
  nailsTask('25', 1795340150, 'Add reminder_at to bookings', 'working', holder: nailsAgent('w17:pZ1', 'codex')),
  nailsTask('26', 1795340151, 'Send the reminder 24 h before', 'working', holder: nailsAgent('w17:pZ2', 'claude')),
  nailsTask('27', 1795340152, 'Tests for the reminder job', 'waiting'),
  nailsTask('28', 1795340153, 'Review', 'waiting'),
  nailsGoal('24', 1795340200, 'Backfill reminder_at on the bookings made before the migration.', 'working',
      tasks: 2, lead: nailsAgent('w17:p38', 'hermes')),
  nailsSaid('31', 1795340300, 'w17:pZ2', 'claude', '26', nailsUpdate),
];

final nailsWaiting = nailsGoal('29', 1795340400, "Send a digest of the week's bookings every Monday.", 'waiting', waiting: 3);

final nailsDone = [
  nailsGoal('20', 1795340500, 'Try the reminder at 09:00 instead of 24 h.', 'canceled',
      tasks: 2, closed: '{"by":"you"}'),
  nailsGoal('21', 1795340600, 'Drop the old cron job once the new one is live.', 'done',
      tasks: 2, closed: '{"by":"itself","commit":"0d41b2e9c4f1aa07b2d6e3f5c8a91b4e0d2c7f13"}',
      result: 'every task of this goal is completed and in main'),
];

AppState nailsState(List<String> entries) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(nailsWelcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(nailsFleet))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(
      '{"type":"channel","channel":"nails","from":0,"entries":[${entries.join(',')}]}'))));
  return reduce(state, const ConnectionEvent(Connection.live));
}

void nailsPhone(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget nailsScreen(AppState state, {ChannelPost? onPost, Map<String?, DateTime> reads = const {}}) => MaterialApp(
      theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
      home: Material(
        color: AtColors.bg,
        child: ChannelScreen(
          state: state,
          workspaceId: 'w17',
          onBack: () {},
          onOpenAgent: (_) {},
          onWatch: () {},
          onUnwatch: () {},
          onPost: onPost ?? (_, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) => true,
          onResume: (_) => true,
          onRetryPost: (_) {},
          onDeletePost: (_) {},
          onRetry: () {},
          pickFiles: () async => null,
          pickMedia: (_, _) async => null,
          readAt: (thread) => reads[thread],
        ),
      ),
    );
