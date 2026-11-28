import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/channel.dart';
import 'package:agent_terminal/screens/quiet_lines.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

String _pane(String id, int tab, String harness, String status, String member) =>
    '{"id":"$id","tab":$tab,"kind":{"kind":"agent","harness":{"name":"$harness"},"status":"$status",'
    '"completion_seq":1,"state_change_seq":1},"title":"","size":{"cols":120,"rows":40},'
    '"seen":false,"member":$member}';

/// nails as `app/channel.html?state=goals` draws it: three goals run, each
/// with its own lead (hermes 01, 02, 03), and hermes 02's two workers.
final _fleet = '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails-development","panes":['
    '${_pane('w17:p38', 1, 'hermes', 'working', '{"lead":true}')},'
    '${_pane('w17:p3G', 2, 'hermes', 'working', '{"lead":true}')},'
    '${_pane('w17:p3S', 3, 'hermes', 'blocked', '{"lead":true}')},'
    '${_pane('w17:pZ1', 4, 'codex', 'working', '{"worker_of":"w17:p3G"}')},'
    '${_pane('w17:pZ2', 5, 'claude', 'working', '{"worker_of":"w17:p3G"}')}'
    '],"channel":{"id":"nails","on_hold":1,"in_play":3}}]}';

const _you = '{"kind":"you"}';
String _agent(String pane, String profile) => '{"kind":"agent","pane":"$pane","profile":"$profile"}';

String _goal(String id, int at, String text, String state,
        {int tasks = 0, String? lead, int? waiting, String? closed, String? result}) =>
    '{"kind":"goal","id":"$id","by":$_you,"at":$at,"text":"$text","state":"$state",'
    '${lead == null ? '' : '"lead":$lead,'}"tasks":$tasks'
    '${waiting == null ? '' : ',"waiting":$waiting'}'
    '${closed == null ? '' : ',"closed":$closed'}'
    '${result == null ? '' : ',"result":"$result"'}}';

AppState _state(List<String> entries) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(
      '{"type":"channel","channel":"nails","from":0,"entries":[${entries.join(',')}]}'))));
  return reduce(state, const ConnectionEvent(Connection.live));
}

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget _screen(AppState state, {ChannelPost? onPost, Map<String?, DateTime> reads = const {}}) => MaterialApp(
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


String _host(int at, String did) => '{"kind":"host","at":$at,"did":$did}';
const _started = '{"kind":"started","lead":"w17:p3G","workers":["w17:pZ1"]}';
String _ended(String name) => '{"kind":"ended","lead":"w17:p3G","worker":"w17:pZ1","name":"$name"}';

const _long =
    'Farmt deleted: nails-development #346, devbox-remote-infra #132 and #133 merged; devbox service, files and slots 8453/8454 removed.';

final _log = [
  _goal('2968', 1795340000, 'Ship decision BW and send me the APK.', 'done',
      tasks: 3, lead: _agent('w17:p3G', 'hermes-2'), closed: '{"by":"lead","name":"claude 04"}', result: 'Merged.'),
  _goal('3073', 1795340100, 'Delete Farmt and free its devbox slots.', 'done',
      tasks: 3, lead: _agent('w17:p3G', 'hermes-2'), closed: '{"by":"lead","name":"claude 04"}', result: _long),
  _host(1795340200, _started),
  _host(1795340260, _ended('hermes 03')),
  _goal('23', 1795340300, 'Reminder email before each booking.', 'working', tasks: 4, lead: _agent('w17:p3G', 'hermes-2')),
];

void main() {
  testWidgets('a finished goal leaves one muted line with a chevron; a tap unfolds it in place and folds it again',
      (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state(_log)));
    await tester.pumpAndSettle();

    final line = find.widgetWithText(QuietResult, _long);
    expect(line, findsOneWidget);
    Text text() => tester.widget<Text>(find.descendant(of: line, matching: find.text(_long)));
    expect(text().maxLines, 1);
    expect(text().style?.color, AtColors.mu);
    final folded = tester.getSize(line).height;
    expect(folded, 44 - 0, reason: 'a 44px target, one line');
    expect(find.descendant(of: line, matching: find.byType(CustomPaint)), findsWidgets, reason: 'the chevron');

    final under = tester.getTopLeft(find.text('Delete Farmt and free its devbox slots.')).dy;
    await tester.tap(line);
    await tester.pump();
    expect(text().maxLines, isNull);
    expect(text().style?.color, AtColors.inkSoft);
    expect(tester.getSize(line).height, greaterThan(folded));
    expect(tester.getTopLeft(find.text('Delete Farmt and free its devbox slots.')).dy, under, reason: 'the row above stays');

    await tester.tap(line);
    await tester.pump();
    expect(text().maxLines, 1);
    expect(tester.getSize(line).height, folded);
    semantics.dispose();
  });

  testWidgets('the goal row above its result still opens the thread; the result does not', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_log)));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(QuietResult, _long));
    await tester.pump();
    expect(find.text('nails › channel'), findsOneWidget);
    await tester.tap(find.text('#3073'));
    await tester.pumpAndSettle();
    expect(find.text('nails › #3073'), findsOneWidget);
  });

  testWidgets('a result that fits its line has no chevron and no tap', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_log)));
    await tester.pumpAndSettle();
    final line = find.widgetWithText(QuietResult, 'Merged.');
    expect(line, findsOneWidget);
    expect(find.descendant(of: line, matching: find.byType(CustomPaint)), findsNothing);
    await tester.tap(line);
    await tester.pump();
    expect(tester.widget<Text>(find.descendant(of: line, matching: find.text('Merged.'))).maxLines, 1);
  });

  testWidgets('a failed goal folds its reason the same way', (tester) async {
    _phone(tester);
    const reason = 'its lead did not start because hermes exited before its first prompt and left nothing to resume';
    await tester.pumpWidget(_screen(_state([
      _goal('30', 1795340000, 'Send the reminder by SMS.', 'failed', tasks: 1, result: reason),
    ])));
    await tester.pumpAndSettle();
    final line = find.widgetWithText(QuietResult, reason);
    expect(find.descendant(of: line, matching: find.text('reason')), findsOneWidget);
    await tester.tap(line);
    await tester.pump();
    expect(tester.widget<Text>(find.descendant(of: line, matching: find.text(reason))).maxLines, isNull);
  });

  testWidgets('host lines in a row fold into one `N updates · time` line that unfolds on a tap', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_log)));
    await tester.pumpAndSettle();
    // The goal's own closing line and the two host lines after it.
    final head = find.textContaining(RegExp(r'^3 updates · '));
    expect(head, findsOneWidget);
    expect(find.text('claude 04 closed #3073'), findsNothing);
    expect(find.text('hermes 02 started codex 01'), findsNothing);

    await tester.tap(head);
    await tester.pump();
    expect(find.text('claude 04 closed #3073'), findsOneWidget);
    expect(find.text('hermes 02 started codex 01'), findsOneWidget);
    expect(find.text('hermes 03 ended · hermes 02 has its work'), findsOneWidget);

    await tester.tap(head);
    await tester.pump();
    expect(find.text('claude 04 closed #3073'), findsNothing);
  });

  testWidgets('a lone host line stays as it is', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state([
      _goal('23', 1795340300, 'Reminder email.', 'working', tasks: 4, lead: _agent('w17:p3G', 'hermes-2')),
      _host(1795340310, _started),
    ])));
    await tester.pumpAndSettle();
    expect(find.text('hermes 02 started codex 01'), findsOneWidget);
    expect(find.textContaining('updates'), findsNothing);
  });

  testWidgets('an open fold stays open when the log changes under it', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_log)));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining(RegExp(r'^3 updates · ')));
    await tester.pump();
    await tester.pumpWidget(_screen(_state([..._log.sublist(0, 4), _host(1795340270, _ended('hermes 04')), _log.last])));
    await tester.pumpAndSettle();
    expect(find.text('claude 04 closed #3073'), findsOneWidget);
    expect(find.textContaining(RegExp(r'^4 updates · ')), findsOneWidget);
  });

  testWidgets('the number column fits #3073 and every row keeps its title where it was', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_log)));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.text('#3073')).height, lessThan(20), reason: 'one line');
    expect(tester.getSize(find.text('#23')).height, lessThan(20));
    expect(tester.getTopLeft(find.text('3 tasks').first).dx, tester.getTopLeft(find.text('4 tasks')).dx);
  });
}
