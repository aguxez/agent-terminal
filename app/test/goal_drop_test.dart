import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/design/layout.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/channel.dart';
import 'package:agent_terminal/screens/goal_drop.dart';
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
        {int tasks = 0, String? lead, int? waiting, String? closed, String? result, String? hold}) =>
    '{"kind":"goal","id":"$id","by":$_you,"at":$at,"text":"$text","state":"$state",'
    '${lead == null ? '' : '"lead":$lead,'}"tasks":$tasks'
    '${waiting == null ? '' : ',"waiting":$waiting'}'
    '${closed == null ? '' : ',"closed":$closed'}'
    '${hold == null ? '' : ',"hold":{"by":${_agent('w17:p3S', 'hermes-3')},"text":"$hold"}'}'
    '${result == null ? '' : ',"result":"$result"'}}';

String _task(String id, int at, String title, String state,
        {String? holder, String goal = '23', String? hold, String? result, List<String> needs = const []}) =>
    '{"kind":"task","id":"$id","by":${_agent('w17:p3G', 'hermes-2')},"at":$at,"title":"$title","state":"$state"'
    '${holder == null ? '' : ',"holder":$holder'}'
    '${hold == null ? '' : ',"hold":{"by":${holder ?? _agent('w17:p3G', 'hermes-2')},"text":"$hold"}'}'
    '${result == null ? '' : ',"result":"$result"'}'
    '${needs.isEmpty ? '' : ',"needs":[${needs.map((n) => '"$n"').join(',')}]'},"goal":"$goal"}';

String _said(String id, int at, String pane, String profile, String thread, String text) =>
    '{"kind":"message","id":"$id","by":${_agent(pane, profile)},"at":$at,"thread":"$thread","text":"$text"}';

const _question = 'A booking inside both windows would get two mails. Send only the earlier one?';
const _step = 'Subject line and the change link are in; the body comes next.';

/// The channel as `app/channel.html?state=goalsopen` draws it: #22 needs you
/// with its held question, #30 failed, #24 with new replies, #23 and #28
/// working, #29 waiting, #19 and #20 done.
final _goals = [
  _goal('19', 1795340000, 'Review the deploy notes before Friday.', 'done',
      tasks: 1, lead: _agent('w17:p9', 'hermes-9'), closed: '{"by":"lead","name":"hermes 03"}'),
  _goal('20', 1795340010, 'Try the reminder at 09:00 instead of 24 h.', 'canceled',
      tasks: 2, closed: '{"by":"you"}'),
  _goal('22', 1795340060, 'Widen the window to 48 h for bookings made late.', 'blocked',
      tasks: 1, lead: _agent('w17:p3S', 'hermes-3')),
  _task('34', 1795340061, 'Widen the reminder window to 48 h', 'blocked',
      goal: '22', holder: _agent('w17:p3S', 'hermes-3'), hold: _question),
  _goal('23', 1795340120, 'Reminder email before each booking\\nAdd a reminder email 24 hours before each booking starts.',
      'working', tasks: 4, lead: _agent('w17:p3G', 'hermes-2')),
  '{"kind":"host","at":1795340130,"did":{"kind":"started","lead":"w17:p3G","workers":["w17:pZ1","w17:pZ2"]}}',
  _task('25', 1795340150, 'Find where bookings are created', 'done', holder: _agent('w17:pZ1', 'codex'), result: 'bookings/create.ts'),
  _task('26', 1795340151, 'Send the reminder 24 h before', 'working', holder: _agent('w17:pZ2', 'claude')),
  _task('27', 1795340152, 'Tests for the reminder job', 'waiting', needs: ['26']),
  _task('28', 1795340153, 'Backfill reminder_at on old rows', 'failed',
      holder: _agent('w17:pZ1', 'codex'), result: 'tests failed: 3 of 41'),
  _said('31', 1795340300, 'w17:pZ2', 'claude', '26', _step),
  _goal('24', 1795340200, 'Backfill reminder_at on the bookings made before the migration.', 'working',
      tasks: 2, lead: _agent('w17:p38', 'hermes')),
  _said('32', 1795340400, 'w17:p38', 'hermes', '24', 'Half of the rows are written.'),
  _goal('30', 1795340210, 'Send the reminder by SMS.', 'failed',
      tasks: 1, lead: _agent('w17:p3S', 'hermes-3'), result: 'no SMS provider is configured'),
  _goal('29', 1795340400, "Send a digest of the week's bookings every Monday.", 'waiting', waiting: 3),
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

Widget _screen(AppState state, {Map<String?, DateTime> reads = const {}, bool reduced = false}) {
  final screen = MaterialApp(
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
        onPost: (_, {thread, mentions = const [], media = const [], resume = false, terms, agrees}) => true,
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
  return reduced
      ? MediaQuery(data: const MediaQueryData(disableAnimations: true, size: Size(412, 915)), child: screen)
      : screen;
}

Finder get _sheetSlide => find.descendant(
  of: find.byType(GoalDropLayer),
  matching: find.byType(FractionalTranslation, skipOffstage: false),
  skipOffstage: false,
);

/// How far the sheet has come down: 0 is shut, 1 is open.
double _shown(WidgetTester tester) {
  final move = _sheetSlide.evaluate().single.widget as FractionalTranslation;
  return 1 + move.translation.dy;
}

Finder _count(String text) => find.text(text);

/// [text] as the drop draws it, not as the log does.
Finder _in(String text) => find.descendant(of: find.byType(GoalDropLayer), matching: find.text(text));

final _seen = DateTime.fromMillisecondsSinceEpoch(1795340350 * 1000);

Future<void> _open(WidgetTester tester) async {
  await tester.tap(find.byWidgetPredicate((w) => w is Semantics && (w.properties.label ?? '').endsWith('open the list')));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('the strip ends in the goals count, the yellow dot while one needs you', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(_screen(_state(_goals), reads: {null: _seen, '24': _seen}));
    await tester.pumpAndSettle();
    expect(_count('4 goals'), findsOneWidget);
    expect(_count('↓'), findsOneWidget);
    expect(find.bySemanticsLabel('4 goals, 1 needs you, open the list'), findsOneWidget);
    expect(_shown(tester), 0);
    semantics.dispose();
  });

  testWidgets('the strip counts the goals still open, not the done, failed or canceled ones', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state([
      _goal('1', 1795340000, 'Old one.', 'done'),
      _goal('2', 1795340010, 'Dropped.', 'canceled'),
      _goal('3', 1795340020, 'Broke.', 'failed'),
      _goal('4', 1795340030, 'Doing it.', 'working'),
    ])));
    await tester.pumpAndSettle();
    expect(_count('1 goal'), findsOneWidget);
  });

  testWidgets('with every goal closed the strip stays and reads 0 goals', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state([_goal('1', 1795340000, 'Old one.', 'done')])));
    await tester.pumpAndSettle();
    expect(_count('0 goals'), findsOneWidget);
  });

  testWidgets('without goals the strip has no count and does not pull', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state([_said('1', 1795340000, 'w17:p3G', 'hermes-2', '1', 'hi')])));
    await tester.pumpAndSettle();
    expect(find.textContaining('goals'), findsNothing);
    expect(find.byType(DropCount), findsNothing);
  });

  testWidgets('the drop groups the goals by what they ask of you, done folded to a count', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_goals), reads: {null: _seen, '24': _seen}));
    await tester.pumpAndSettle();
    await _open(tester);
    expect(_shown(tester), 1);

    expect(_in('// needs you · 1'), findsOneWidget);
    expect(_in('// failed · 1'), findsOneWidget);
    expect(_in('// new replies · 1'), findsOneWidget);
    expect(_in('// working · 1'), findsOneWidget);
    expect(_in('// waiting · 1'), findsOneWidget);
    expect(_in('// done · 2 ↓'), findsOneWidget);

    // The order is the board's: needs you, failed, new replies, working, waiting, done.
    final tops = [
      for (final head in ['// needs you · 1', '// failed · 1', '// new replies · 1', '// working · 1', '// waiting · 1', '// done · 2 ↓'])
        tester.getTopLeft(_in(head)).dy,
    ];
    expect([...tops]..sort(), tops);

    // A row: number and title, state line, one line of what it needs or how far it got.
    expect(_in('Widen the window to 48 h for bookings made late.'), findsOneWidget);
    expect(_in('needs you · hermes 03'), findsOneWidget);
    expect(_in('#34 · $_question'), findsOneWidget);
    expect(_in('failed'), findsOneWidget);
    expect(_in('no SMS provider is configured'), findsOneWidget);
    expect(_in('1 new'), findsNothing);
    expect(_in('working · hermes 01 · 1 new'), findsOneWidget);
    expect(_in('Half of the rows are written.'), findsNothing, reason: 'a goal speaks of its tasks, not its last reply');
    expect(_in('1 of 4 tasks done'), findsOneWidget);
    expect(_in('waiting'), findsOneWidget);
    expect(_in('waits for a free lead'), findsOneWidget);

    // Done is a count until you open it.
    expect(_in('Review the deploy notes before Friday.'), findsNothing);
    await tester.tap(_in('// done · 2 ↓'));
    await tester.pumpAndSettle();
    expect(_in('// done · 2 ↑'), findsOneWidget);
    expect(_in('Review the deploy notes before Friday.'), findsOneWidget);
    expect(_in('hermes 03 closed #19'), findsOneWidget);
  });

  testWidgets('a goal that is working with replies you have not read rises to new replies', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_goals), reads: {null: _seen, '24': _seen}));
    await tester.pumpAndSettle();
    await _open(tester);
    final newHead = tester.getTopLeft(_in('// new replies · 1')).dy;
    final row = tester.getTopLeft(_in('Backfill reminder_at on the bookings made before the migration.')).dy;
    final working = tester.getTopLeft(_in('// working · 1')).dy;
    expect(newHead, lessThan(row));
    expect(row, lessThan(working));
  });

  testWidgets('the pull follows the finger 1:1 and opens past 40% of its height', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_goals), reads: {null: _seen, '24': _seen}));
    await tester.pumpAndSettle();
    final strip = tester.getCenter(find.byType(DropPull).first);
    final gesture = await tester.startGesture(strip);
    await gesture.moveBy(const Offset(0, 30));
    await tester.pump();
    final height = _sheetHeight(tester);
    expect(_shown(tester), closeTo(30 / height, 0.01));
    await gesture.moveBy(const Offset(0, 50));
    await tester.pump();
    expect(_shown(tester), closeTo(80 / height, 0.01));
    final ticks = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      ticks.add(call);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await gesture.moveBy(Offset(0, height * 0.4));
    await tester.pump();
    expect(ticks.where((c) => c.method == 'HapticFeedback.vibrate').length, 1, reason: 'one tick at 40%');
    await gesture.up();
    await tester.pumpAndSettle();
    expect(_shown(tester), 1);
    expect(find.bySemanticsLabel('4 goals, 1 needs you, close the list'), findsOneWidget);
  });

  testWidgets('let go early it returns on the spring, and a flick opens at any distance', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_goals), reads: {null: _seen, '24': _seen}));
    await tester.pumpAndSettle();
    final strip = tester.getCenter(find.byType(DropPull).first);
    var gesture = await tester.startGesture(strip);
    await gesture.moveBy(const Offset(0, 40));
    await tester.pump(const Duration(milliseconds: 400));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(_shown(tester), 0, reason: 'a slow 40px is under 40% of the list');

    gesture = await tester.startGesture(strip);
    await gesture.moveBy(const Offset(0, 25), timeStamp: const Duration(milliseconds: 16));
    await gesture.moveBy(const Offset(0, 25), timeStamp: const Duration(milliseconds: 32));
    await gesture.up(timeStamp: const Duration(milliseconds: 33));
    await tester.pumpAndSettle();
    expect(_shown(tester), 1, reason: '50px in 32ms is a flick');
  });

  testWidgets('a sideways first move never pulls', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_goals), reads: {null: _seen, '24': _seen}));
    await tester.pumpAndSettle();
    final strip = tester.getCenter(find.byType(DropPull).first);
    final gesture = await tester.startGesture(strip);
    await gesture.moveBy(const Offset(12, 0));
    await gesture.moveBy(const Offset(0, 60));
    await tester.pump();
    expect(_shown(tester), 0);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(_shown(tester), 0);
  });

  testWidgets('it shuts by dragging up, a tap on the scrim, the count and Back', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_goals), reads: {null: _seen, '24': _seen}));
    await tester.pumpAndSettle();

    await _open(tester);
    await tester.dragFrom(tester.getCenter(find.byType(DropPull).first), const Offset(0, -350));
    await tester.pumpAndSettle();
    expect(_shown(tester), 0, reason: 'dragged up from the strip');

    await _open(tester);
    await tester.tapAt(const Offset(206, 880));
    await tester.pumpAndSettle();
    expect(_shown(tester), 0, reason: 'a tap on the scrim over the box');

    await _open(tester);
    await tester.tap(find.text('↑'));
    await tester.pumpAndSettle();
    expect(_shown(tester), 0, reason: 'the count is a button');

    await _open(tester);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(_shown(tester), 0, reason: 'Back shuts the list before it leaves the channel');
    expect(find.text('nails › channel'), findsOneWidget);
  });

  testWidgets('a tap on a goal opens its thread and the drop is shut when you come back', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_goals), reads: {null: _seen, '24': _seen}));
    await tester.pumpAndSettle();
    await _open(tester);
    await tester.tap(_in('Reminder email before each booking'));
    await tester.pumpAndSettle();
    expect(find.text('nails › #23'), findsOneWidget);
    expect(_shown(tester), 0, reason: "the goal's own drop starts shut");
  });

  testWidgets('a swipe right opens the thread, 1:1 to 40% of the row with open › under it', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_goals), reads: {null: _seen, '24': _seen}));
    await tester.pumpAndSettle();
    await _open(tester);
    final row = _in('Send the reminder by SMS.');
    final from = tester.getCenter(row);
    final rest = tester.getTopLeft(row).dx;
    final gesture = await tester.startGesture(from);
    await gesture.moveBy(const Offset(60, 0));
    await tester.pump();
    expect(_in('open ›'), findsOneWidget);
    expect(tester.getTopLeft(row).dx, closeTo(rest + 60, 1.5), reason: 'the face follows the finger 1:1');
    await gesture.moveBy(const Offset(120, 0));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('nails › #30'), findsOneWidget);
  });

  testWidgets('a row let go before the tick returns on the spring', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_goals), reads: {null: _seen, '24': _seen}));
    await tester.pumpAndSettle();
    await _open(tester);
    final row = _in('Send the reminder by SMS.');
    final left = tester.getTopLeft(row).dx;
    final gesture = await tester.startGesture(tester.getCenter(row));
    await gesture.moveBy(const Offset(50, 0));
    await tester.pump(const Duration(milliseconds: 300));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(row).dx, left);
    expect(find.text('nails › channel'), findsOneWidget);
    expect(_shown(tester), 1);
  });

  testWidgets('a swipe left sends what asks something of you to the back of its group; the rest only open', (tester) async {
    _phone(tester);
    final more = [
      ..._goals,
      _goal('31', 1795340500, 'Print the receipts in Spanish.', 'failed', tasks: 1, lead: _agent('w17:p3S', 'hermes-3'), result: 'no template'),
    ];
    await tester.pumpWidget(_screen(_state(more), reads: {null: _seen, '24': _seen}));
    await tester.pumpAndSettle();
    await _open(tester);

    double at(String title) => tester.getTopLeft(_in(title)).dy;
    expect(at('Send the reminder by SMS.'), lessThan(at('Print the receipts in Spanish.')));

    final first = tester.getCenter(_in('Send the reminder by SMS.'));
    final gesture = await tester.startGesture(first);
    await gesture.moveBy(const Offset(-60, 0));
    await tester.pump();
    expect(_in('later'), findsOneWidget);
    await gesture.moveBy(const Offset(-160, 0));
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(at('Print the receipts in Spanish.'), lessThan(at('Send the reminder by SMS.')));
    expect(find.text('nails › channel'), findsOneWidget, reason: 'later opens nothing');

    // Working rows have no later: a swipe left only resists.
    final working = _in('Reminder email before each booking');
    final left = tester.getTopLeft(working).dx;
    final g = await tester.startGesture(tester.getCenter(working));
    await g.moveBy(const Offset(-120, 0));
    await tester.pump();
    expect(_in('later'), findsNothing);
    expect(tester.getTopLeft(working).dx, closeTo(left - 30, 1.5), reason: 'a quarter of the finger');
    await g.up();
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(working).dx, left);
  });

  testWidgets('a tap on a goal and a vertical drag on a row scroll, never swipe', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_goals), reads: {null: _seen, '24': _seen}));
    await tester.pumpAndSettle();
    await _open(tester);
    final row = _in('Send the reminder by SMS.');
    final left = tester.getTopLeft(row).dx;
    final gesture = await tester.startGesture(tester.getCenter(row));
    await gesture.moveBy(const Offset(2, 12));
    await gesture.moveBy(const Offset(20, 0));
    await tester.pump();
    expect(tester.getTopLeft(row).dx, left);
    await gesture.up();
    await tester.pumpAndSettle();
    expect(find.text('nails › channel'), findsOneWidget);
  });

  testWidgets('reduced motion lands every change at once and keeps the drags tracking', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_state(_goals), reads: {null: _seen, '24': _seen}, reduced: true));
    await tester.pumpAndSettle();
    await tester.tap(find.text('↓'));
    await tester.pump();
    expect(_shown(tester), 1, reason: 'no travel');
    await tester.tap(find.text('↑'));
    await tester.pump();
    expect(_shown(tester), 0);

    final gesture = await tester.startGesture(tester.getCenter(find.byType(DropPull).first));
    await gesture.moveBy(const Offset(0, 40));
    await tester.pump();
    expect(_shown(tester), closeTo(40 / _sheetHeight(tester), 0.01), reason: 'the drag still tracks');
    await gesture.up();
    await tester.pump();
    expect(_shown(tester), 0);
  });

  group('inside a goal', () {
    Future<void> goal23(WidgetTester tester, {Map<String?, DateTime> reads = const {}}) async {
      await tester.pumpWidget(_screen(_state(_goals), reads: reads));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('goal 23, 4 tasks, working, hermes 02'));
      await tester.pumpAndSettle();
    }

    testWidgets("the strip holds the goal's own agents and ends in N tasks ↓", (tester) async {
      _phone(tester);
      await goal23(tester);
      expect(find.text('nails › #23'), findsOneWidget);
      expect(find.text('2 tasks'), findsOneWidget);
      expect(find.text('↓'), findsOneWidget);
      expect(find.bySemanticsLabel('hermes 02, lead, working'), findsOneWidget);
      expect(find.bySemanticsLabel('codex 01, working'), findsNothing, reason: 'its tasks here are done or failed');
      expect(find.bySemanticsLabel('claude 01, working'), findsOneWidget);
      expect(find.bySemanticsLabel('hermes 01, lead, working'), findsNothing, reason: "another goal's lead");
      expect(find.bySemanticsLabel('hermes 03, lead, needs you'), findsNothing);
    });

    testWidgets('the same pull drops its tasks: failed, working, waiting, done folded', (tester) async {
      _phone(tester);
      await goal23(tester);
      await _open(tester);
      expect(_in('// failed · 1'), findsOneWidget);
      expect(_in('// working · 1'), findsOneWidget);
      expect(_in('// waiting · 1'), findsOneWidget);
      expect(_in('// done · 1 ↓'), findsOneWidget);
      expect(_in('Backfill reminder_at on old rows'), findsOneWidget);
      expect(find.textContaining('failed · codex 01'), findsOneWidget);
      expect(_in('tests failed: 3 of 41'), findsOneWidget);
      expect(find.textContaining('working · claude 01'), findsOneWidget);
      expect(_in(_step), findsOneWidget, reason: "a working task's last word");
      expect(_in('waiting · on #26'), findsOneWidget);
      expect(_in('Find where bookings are created'), findsNothing);
      await tester.tap(_in('// done · 1 ↓'));
      await tester.pumpAndSettle();
      expect(_in('Find where bookings are created'), findsOneWidget);
    });

    testWidgets('a task opens its thread, and Back returns to the goal', (tester) async {
      _phone(tester);
      await goal23(tester);
      await _open(tester);
      await tester.tap(_in('Send the reminder 24 h before'));
      await tester.pumpAndSettle();
      expect(find.text('nails › #26'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Back to the channel'));
      await tester.pumpAndSettle();
      expect(find.text('nails › #23'), findsOneWidget);
      expect(_shown(tester), 0);
    });

    testWidgets('the count carries the yellow dot while a task needs you', (tester) async {
      _phone(tester);
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(_screen(_state([_goals[2], _goals[3]])));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel(RegExp('^goal 22, 1 task, needs you')));
      await tester.pumpAndSettle();
      expect(find.bySemanticsLabel('1 task, 1 needs you, open the list'), findsOneWidget);
      await _open(tester);
      expect(_in('// needs you · 1'), findsOneWidget);
      expect(_in('#34'), findsOneWidget);
      expect(_in(_question), findsWidgets);
      semantics.dispose();
    });

    testWidgets("the goal's chat draws no task lines", (tester) async {
      _phone(tester);
      await goal23(tester);
      await tester.pumpAndSettle();
      expect(_in('Send the reminder 24 h before'), findsNothing);
      expect(_in('Backfill reminder_at on old rows'), findsNothing);
    });

    testWidgets("a task's own thread has no strip and no drop", (tester) async {
      _phone(tester);
      await goal23(tester);
      await _open(tester);
      await tester.tap(_in('Send the reminder 24 h before'));
      await tester.pumpAndSettle();
      expect(find.textContaining('tasks'), findsNothing);
      expect(find.byType(DropPull), findsNothing);
    });
  });

  group('on an expanded window (BD)', () {
    void tablet(WidgetTester tester) {
      tester.view.physicalSize = const Size(1040, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
    }

    testWidgets('the list is a 320px pane beside the log, always open, with no count, scrim or pull', (tester) async {
      tablet(tester);
      await tester.pumpWidget(_screen(_state(_goals), reads: {null: _seen, '24': _seen}));
      await tester.pumpAndSettle();
      expect(_in('// needs you · 1'), findsOneWidget);
      expect(_in('// done · 2 ↓'), findsOneWidget);
      expect(tester.getSize(find.byType(GoalDropLayer)).width, 320);
      expect(tester.getTopRight(find.byType(GoalDropLayer)).dx, 1040 - atPaneWidth(1040),
          reason: "left of the switcher's pane, which keeps its column");
      expect(find.byType(DropCount), findsNothing);
      expect(find.byType(DropScrim), findsNothing);
      expect(find.text('4 goals'), findsNothing);
    });

    testWidgets("a row in the pane opens its goal, and Back from there returns to the channel with the pane", (tester) async {
      tablet(tester);
      await tester.pumpWidget(_screen(_state(_goals), reads: {null: _seen, '24': _seen}));
      await tester.pumpAndSettle();
      await tester.tap(_in('Send the reminder by SMS.'));
      await tester.pumpAndSettle();
      expect(find.text('nails › #30'), findsOneWidget);
    });
  });
}

double _sheetHeight(WidgetTester tester) => (_sheetSlide.evaluate().single.renderObject! as RenderBox).size.height;
