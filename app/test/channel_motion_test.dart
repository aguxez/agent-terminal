import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/channel.dart';
import 'package:agent_terminal/screens/conversation.dart';
import 'package:agent_terminal/screens/page_turn.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:flutter/services.dart';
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

String _task(String id, int at, String title, String state, {String? holder, String goal = '23'}) =>
    '{"kind":"task","id":"$id","by":${_agent('w17:p3G', 'hermes-2')},"at":$at,"title":"$title","state":"$state"'
    '${holder == null ? '' : ',"holder":$holder'},"goal":"$goal"}';

String _said(String id, int at, String pane, String profile, String thread, String text) =>
    '{"kind":"message","id":"$id","by":${_agent(pane, profile)},"at":$at,"thread":"$thread","text":"$text"}';

const _plan = "Four tasks: the migration, the job, its tests and the review. codex 01 takes #25, claude 01 #26.";
const _update = 'Job scheduled with the existing queue; writing the template now.';

/// The goals frame, and #23's own tasks and replies, which the channel's log
/// leaves to the goal's thread.
final _goals = [
  _goal('19', 1795340000, 'Review the deploy notes before Friday.', 'done',
      tasks: 1, lead: _agent('w17:p9', 'hermes-9'), closed: '{"by":"lead","name":"hermes 03"}'),
  _goal('22', 1795340060, 'Widen the window to 48 h for bookings made late.', 'blocked',
      tasks: 1, lead: _agent('w17:p3S', 'hermes-3')),
  _goal('23', 1795340120, 'Reminder email before each booking\\nAdd a reminder email 24 hours before each booking starts.',
      'working', tasks: 4, lead: _agent('w17:p3G', 'hermes-2')),
  '{"kind":"host","at":1795340130,"did":{"kind":"started","lead":"w17:p3G","workers":["w17:pZ1","w17:pZ2"]}}',
  _said('30', 1795340140, 'w17:p3G', 'hermes-2', '23', _plan),
  _task('25', 1795340150, 'Add reminder_at to bookings', 'working', holder: _agent('w17:pZ1', 'codex')),
  _task('26', 1795340151, 'Send the reminder 24 h before', 'working', holder: _agent('w17:pZ2', 'claude')),
  _task('27', 1795340152, 'Tests for the reminder job', 'waiting'),
  _task('28', 1795340153, 'Review', 'waiting'),
  _goal('24', 1795340200, 'Backfill reminder_at on the bookings made before the migration.', 'working',
      tasks: 2, lead: _agent('w17:p38', 'hermes')),
  _said('31', 1795340300, 'w17:pZ2', 'claude', '26', _update),
];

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

Finder _line(String label) => find.bySemanticsLabel(label);

/// The open goal thread: its lead's plan, which only that thread draws.
Finder _inThread() => find.textContaining('Four tasks');

Future<void> _openThread(WidgetTester tester) async {
  await tester.pumpWidget(_screen(_state(_goals)));
  await tester.pumpAndSettle();
  await tester.tap(_line('goal 23, 4 tasks, working, hermes 02'));
  await tester.pumpAndSettle();
}

double _bodyLeft(WidgetTester tester) =>
    tester.getTopLeft(find.descendant(of: find.byType(PageTurn), matching: find.byType(Column)).first).dx;

double _bodyOpacity(WidgetTester tester) => tester
    .widgetList<Opacity>(find.ancestor(of: find.byType(PageTurn), matching: find.byType(Opacity)))
    .fold(1.0, (a, o) => a * o.opacity);

void main() {
  testWidgets('a thread opens with its replies 16px under the head, coming in from 16px right', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_goals)));
    await tester.pumpAndSettle();
    await tester.tap(_line('goal 23, 4 tasks, working, hermes 02'));
    await tester.pump();
    await tester.pump(AtMotion.tFlip ~/ 2);
    expect(_bodyLeft(tester), greaterThan(0), reason: 'still on its way from the right');
    await tester.pumpAndSettle();
    expect(_bodyLeft(tester), 0);

    final log = tester.widgetList<LazyLog>(find.byType(LazyLog));
    expect(log.single.padding, const EdgeInsets.fromLTRB(20, 16, 20, 20));
  });

  testWidgets('the channel keeps its 2px under the strip and comes back in from the left', (tester) async {
    _phone(tester);
    await _openThread(tester);
    await tester.tap(find.bySemanticsLabel('Back to the channel'));
    await tester.pump();
    await tester.pump(AtMotion.tFlip ~/ 2);
    expect(_bodyLeft(tester), lessThan(0));
    await tester.pumpAndSettle();
    expect(_bodyLeft(tester), 0);
    final log = tester.widgetList<LazyLog>(find.byType(LazyLog));
    expect(log.single.padding, const EdgeInsets.fromLTRB(20, 2, 20, 20));
  });

  testWidgets('the edge swipe carries head, replies and box 1:1 and fades; early release springs back', (tester) async {
    _phone(tester);
    await _openThread(tester);
    final box = find.byType(TextField);
    final boxAt = tester.getTopLeft(box).dx;
    final gesture = await tester.startGesture(const Offset(6, 400));
    await gesture.moveBy(const Offset(60, 0));
    await tester.pump();
    await gesture.moveBy(const Offset(40, 0));
    await tester.pump();
    expect(_bodyLeft(tester), closeTo(100, 1));
    expect(tester.getTopLeft(box).dx - boxAt, closeTo(100, 1));
    expect(_bodyOpacity(tester), closeTo(1 - 100 / 412, 0.01));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(_bodyLeft(tester), 0);
    expect(_inThread(), findsOneWidget, reason: 'the thread stays');
  });

  testWidgets('past 40% the swipe goes back, with one tick, and the channel comes in from the left', (tester) async {
    _phone(tester);
    final ticks = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'HapticFeedback.vibrate') ticks.add(call);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await _openThread(tester);
    final gesture = await tester.startGesture(const Offset(6, 400));
    await gesture.moveBy(const Offset(100, 0));
    await tester.pump();
    expect(ticks, isEmpty);
    await gesture.moveBy(const Offset(80, 0));
    await tester.pump();
    await gesture.moveBy(const Offset(20, 0));
    await tester.pump();
    expect(ticks, hasLength(1));
    await gesture.up();
    await tester.pump();
    await tester.pump(AtMotion.tFlip ~/ 2);
    expect(_inThread(), findsNothing);
    expect(_bodyLeft(tester), lessThan(0));
    await tester.pumpAndSettle();
    expect(_bodyLeft(tester), 0);
    expect(find.byType(YouBlock), findsNWidgets(4));
  });

  testWidgets('a flick faster than 0.5 px/ms goes back from a short drag', (tester) async {
    _phone(tester);
    await _openThread(tester);
    await tester.flingFrom(const Offset(6, 400), const Offset(80, 0), 1200);
    await tester.pumpAndSettle();
    expect(_inThread(), findsNothing);
  });

  testWidgets('a finger catches the spring and carries on from where it is', (tester) async {
    _phone(tester);
    await _openThread(tester);
    var gesture = await tester.startGesture(const Offset(6, 400));
    await gesture.moveBy(const Offset(100, 0));
    await tester.pump();
    await gesture.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    final caught = _bodyLeft(tester);
    expect(caught, inInclusiveRange(1, 99));
    gesture = await tester.startGesture(const Offset(6, 400));
    await gesture.moveBy(const Offset(30, 0));
    await tester.pump();
    expect(_bodyLeft(tester), closeTo(caught + 30, 3));
    await gesture.up();
    await tester.pumpAndSettle();
  });

  testWidgets('a swipe from anywhere in the log is back, but a drag from the box is not (BU)', (tester) async {
    _phone(tester);
    await _openThread(tester);
    final box = tester.getCenter(find.byType(TextField));
    await tester.dragFrom(Offset(6, box.dy), const Offset(250, 0));
    await tester.pumpAndSettle();
    expect(_inThread(), findsOneWidget, reason: 'the box takes no swipe');
    expect(_bodyLeft(tester), 0);

    await tester.dragFrom(const Offset(200, 400), const Offset(250, 0));
    await tester.pumpAndSettle();
    expect(_inThread(), findsNothing, reason: 'not only the edge: the middle of the log goes back too');
  });

  testWidgets('reduced motion makes opening instant but the swipe still follows the finger', (tester) async {
    _phone(tester);
    tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await tester.pumpWidget(_screen(_state(_goals)));
    await tester.pumpAndSettle();
    await tester.tap(_line('goal 23, 4 tasks, working, hermes 02'));
    await tester.pump();
    expect(_bodyLeft(tester), 0);
    final gesture = await tester.startGesture(const Offset(6, 400));
    await gesture.moveBy(const Offset(100, 0));
    await tester.pump();
    expect(_bodyLeft(tester), closeTo(100, 1));
    await gesture.up();
    await tester.pump();
    expect(_bodyLeft(tester), 0, reason: 'let go early, it is back at once');
  });
}
