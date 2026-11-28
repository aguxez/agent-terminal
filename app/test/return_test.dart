import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/derive.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["m","{pane}"]}';
const _fleet = r'''{"type":"fleet","revision":1,"workspaces":[{"id":"w1","label":"x","repo":null,"linked_worktree":false,"panes":[
 {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"done","completion_seq":3,"state_change_seq":4},"title":"t","size":{"cols":80,"rows":24},"seen":false}]}]}''';

AppState _state(Map<String, List<Turn>> turns) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  state = reduce(state, const ConnectionEvent(Connection.live));
  return state.copyWith(turns: turns);
}

/// You last spoke 52 minutes ago, the agent ran four tools and answered.
final _away = DateTime.now().subtract(const Duration(minutes: 52)).millisecondsSinceEpoch ~/ 1000;

List<Turn> _catchingUp({int before = 3}) => [
  for (var i = 0; i < before; i++) ...[
    YouTurn(text: 'earlier ask $i', at: 1, answered: true),
    ToolTurn(verb: 'ran', title: 'old build $i'),
    const AgentTurn(text: 'ok', complete: true),
  ],
  YouTurn(text: 'rebuild and rerun', at: _away, answered: false),
  const ToolTurn(verb: 'ran', title: 'build the apk'),
  const ToolTurn(verb: 'ran', title: 'run the suite'),
  const ToolTurn(verb: 'edit', title: 'raise the boot timeout'),
  const ToolTurn(verb: 'read', title: 'maestro report'),
  const AgentTurn(text: 'done', complete: true),
];

Widget _screen(AppState state, {bool sinceLeft = true, bool still = false}) => MaterialApp(
  builder: (context, app) => MediaQuery(
    data: MediaQuery.of(context).copyWith(disableAnimations: still),
    child: app!,
  ),
  home: Material(
    child: TerminalScreen(
      state: state,
      paneId: 'w1:p1',
      native: FakeAtNative(),
      initialView: TerminalView.zen,
      openRaw: (_) async => throw StateError('zen only'),
      sinceLeft: sinceLeft,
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

Future<void> _open(WidgetTester tester, Widget screen) async {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(screen);
  await tester.pumpAndSettle();
}

bool _visible(WidgetTester tester, String text) =>
    find.text(text).hitTestable().evaluate().isNotEmpty;

void main() {
  testWidgets('a ready open shows the divider over your last message', (tester) async {
    await _open(tester, _screen(_state({'w1:p1': _catchingUp()})));
    expect(find.text('since you left · 52 min'), findsOneWidget);
    expect(_visible(tester, 'rebuild and rerun'), isTrue);
    // below the divider, the run of four tool lines is one line
    expect(find.text('did'), findsOneWidget);
    expect(find.text('ran 2 · edit 1 · read 1'), findsOneWidget);
    expect(_visible(tester, 'build the apk'), isFalse);
  });

  testWidgets('nothing when the agent was not ready when you opened it', (tester) async {
    await _open(tester, _screen(_state({'w1:p1': _catchingUp()}), sinceLeft: false));
    expect(find.textContaining('since you left'), findsNothing);
    expect(find.text('did'), findsNothing);
    expect(_visible(tester, 'build the apk'), isTrue);
  });

  testWidgets('tap did to unfold the run, tap again to fold it', (tester) async {
    await _open(tester, _screen(_state({'w1:p1': _catchingUp()})));
    await tester.tap(find.text('did'));
    await tester.pumpAndSettle();
    expect(_visible(tester, 'build the apk'), isTrue);
    expect(_visible(tester, 'done'), isTrue);
    expect(find.text('hide'), findsOneWidget);
    for (final line in ['build the apk', 'maestro report']) {
      final ink = tester.widget<Opacity>(find.ancestor(of: find.text(line), matching: find.byType(Opacity)).first);
      expect(ink.opacity, 1, reason: 'every line lands, the last one too');
    }

    await tester.tap(find.text('did'));
    await tester.pumpAndSettle();
    expect(_visible(tester, 'build the apk'), isFalse);
    expect(_visible(tester, 'done'), isTrue);
  });

  testWidgets('the run closes over time, not in a snap', (tester) async {
    await _open(tester, _screen(_state({'w1:p1': _catchingUp()})));
    double gap() =>
        tester.getTopLeft(find.text('done', skipOffstage: false)).dy -
        tester.getTopLeft(find.text('did')).dy;
    final folded = gap();

    await tester.tap(find.text('did'));
    await tester.pumpAndSettle();
    final open = gap();
    expect(open, greaterThan(folded + 40));

    await tester.tap(find.text('did'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(gap(), allOf(greaterThan(folded + 8), lessThan(open - 8)));
    await tester.pumpAndSettle();
    expect(gap(), folded);
  });

  testWidgets('reduced motion unfolds and folds in place', (tester) async {
    await _open(tester, _screen(_state({'w1:p1': _catchingUp()}), still: true));
    double gap() =>
        tester.getTopLeft(find.text('done', skipOffstage: false)).dy -
        tester.getTopLeft(find.text('did')).dy;
    final folded = gap();
    await tester.tap(find.text('did'));
    await tester.pump();
    expect(gap(), greaterThan(folded + 40));
  });

  testWidgets('sending ends the catch-up: divider and folds go', (tester) async {
    await _open(tester, _screen(_state({'w1:p1': _catchingUp()})));
    expect(find.text('since you left · 52 min'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'ship it');
    await tester.pump();
    await tester.tap(find.text('↵'));
    await tester.pumpAndSettle();

    expect(find.textContaining('since you left'), findsNothing);
    expect(find.text('did'), findsNothing);
    expect(_visible(tester, 'build the apk'), isTrue);
  });

  testWidgets('a long chat opens at the divider with new below', (tester) async {
    final turns = <Turn>[
      for (var i = 0; i < 40; i++) ...[
        YouTurn(text: 'ask $i', at: 1, answered: true),
        AgentTurn(text: List.filled(i % 7 + 1, 'reply $i').join('\n\n'), complete: true),
      ],
      YouTurn(text: 'rebuild and rerun', at: _away, answered: false),
      for (var i = 0; i < 6; i++) ...[
        ToolTurn(verb: 'ran', title: 'step $i'),
        AgentTurn(text: List.filled(6, 'after $i').join('\n\n'), complete: true),
      ],
    ];
    await _open(tester, _screen(_state({'w1:p1': turns})));

    final list = tester.getTopLeft(find.byType(CustomScrollView)).dy;
    final divider = tester.getTopLeft(find.text('since you left · 52 min')).dy;
    expect(divider - list, inInclusiveRange(0, 60));
    expect(find.text('new below ↓'), findsOneWidget);

    await tester.tap(find.text('new below ↓'));
    await tester.pumpAndSettle();
    expect(find.text('new below ↓'), findsNothing);
    expect(_visible(tester, 'after 5'), isTrue);
  });

  test('isReady reads the pane as it was when you opened it', () {
    Pane pane(AgentStatus status, {bool seen = false}) => Pane(
      id: 'w1:p1',
      tab: 1,
      kind: AgentKind(harness: const HermesHarness(), status: status, completionSeq: 0, stateChangeSeq: 1),
      title: 't',
      size: const GridSize(cols: 80, rows: 24),
      seen: seen,
    );
    expect(isReady(pane(AgentStatus.blocked)), isTrue);
    expect(isReady(pane(AgentStatus.done)), isTrue);
    expect(isReady(pane(AgentStatus.done, seen: true)), isFalse);
    expect(isReady(pane(AgentStatus.working)), isFalse);
    expect(isReady(pane(AgentStatus.idle)), isFalse);
  });
}
