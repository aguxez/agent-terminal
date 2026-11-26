import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/home.dart';
import 'package:agent_terminal/screens/surface.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

String _pane(String id, int tab) =>
    '{"id":"$id","tab":$tab,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"idle",'
    '"completion_seq":1,"state_change_seq":1},"title":"","size":{"cols":120,"rows":40},"seen":true}';

/// nails has a channel; datfit has none.
final _fleet =
    '{"type":"fleet","revision":3,"workspaces":['
    '{"id":"w1","label":"datfit","repo":"datfit","linked_worktree":false,"path":"/home/aguxez/src/datfit",'
    '"panes":[${_pane('w1:p1', 1)}]},'
    '{"id":"w17","label":"nails","repo":"nails","linked_worktree":false,"path":"/home/aguxez/workspace/nails",'
    '"panes":[${_pane('w17:p1', 1)}],"channel":{"id":"nails","on_hold":0,"in_play":1}}]}';

AppState _state() {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  return reduce(state, const ConnectionEvent(Connection.live));
}

/// What a swipe on a row asked for, in order.
final class _Asked implements SurfaceGesture {
  final updates = <double>[];
  bool? landed;

  @override
  double get carried => 0;

  @override
  void update(double travel) => updates.add(travel);

  @override
  void settle({required bool lands, required double velocity}) => landed = lands;

  @override
  void cancel() => landed = false;
}

class _Home {
  _Home({bool nudge = false}) : _nudge = ValueNotifier(nudge);

  /// Whether the app still wants the nudge; `onNudged` clears it and Home
  /// rebuilds, as the app does when it saves the setting.
  final ValueNotifier<bool> _nudge;
  final begun = <String>[];
  final opened = <String>[];
  final opening = <String>[];
  final held = <String>[];
  var nudged = 0;
  final gestures = <_Asked>[];

  Widget build() => MaterialApp(
    theme: ThemeData(useMaterial3: false, fontFamily: AtFonts.sans),
    home: Material(
      color: AtColors.bg,
      child: ListenableBuilder(
        listenable: _nudge,
        builder: (_, _) => HomeScreen(
          state: _state(),
          settings: const Settings(),
          onOpenAgent: (_) {},
          onOpenWorkspace: (workspace) => held.add(workspace.label),
          onOpenDrawer: (workspace) => opened.add(workspace.label),
          onAgentMenu: (_) {},
          onHomeMenu: () {},
          onSettings: () {},
          onRetry: () {},
          onPairAgain: () {},
          channelSwipe: ChannelSwipe(
            begin: (workspace) {
              begun.add(workspace.label);
              final asked = _Asked();
              gestures.add(asked);
              return asked;
            },
            open: (workspace) => opening.add(workspace.label),
            nudge: _nudge.value,
            onNudged: () {
              nudged++;
              _nudge.value = false;
            },
          ),
        ),
      ),
    ),
  );
}

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  testWidgets('a row with a channel carries it in under a swipe left; its tap and hold are still its own', (
    tester,
  ) async {
    _phone(tester);
    final home = _Home();
    await tester.pumpWidget(home.build());

    final row = tester.getCenter(find.text('nails'));
    await tester.dragFrom(Offset(300, row.dy), const Offset(-150, 0));
    await tester.pump();
    expect(home.begun, ['nails']);
    expect(home.gestures.single.updates.last, closeTo(150, 1), reason: 'the finger\'s travel, from where it came down');
    expect(home.gestures.single.landed, isNotNull);
    expect(home.opened, isEmpty, reason: 'a swipe is not the row\'s tap');
    expect(home.held, isEmpty, reason: 'nor its hold');

    await tester.tapAt(Offset(300, row.dy));
    await tester.pump();
    expect(home.opened, ['nails'], reason: 'a tap still opens the drawer');

    final hold = await tester.startGesture(Offset(300, row.dy));
    await tester.pump(const Duration(milliseconds: 700));
    await hold.up();
    await tester.pump();
    expect(home.held, ['nails'], reason: 'a hold still opens the workspace menu');
  });

  testWidgets('a row with no channel does not move, and neither does empty Home', (tester) async {
    _phone(tester);
    final home = _Home();
    await tester.pumpWidget(home.build());

    await tester.dragFrom(Offset(300, tester.getCenter(find.text('datfit')).dy), const Offset(-150, 0));
    await tester.dragFrom(const Offset(300, 700), const Offset(-150, 0));
    await tester.pump();
    expect(home.begun, isEmpty);
  });

  testWidgets('a swipe right, or down, on a channel row does nothing', (tester) async {
    _phone(tester);
    final home = _Home();
    await tester.pumpWidget(home.build());

    final row = tester.getCenter(find.text('nails'));
    await tester.dragFrom(Offset(200, row.dy), const Offset(150, 0));
    await tester.dragFrom(Offset(200, row.dy), const Offset(0, 90));
    await tester.pump();
    expect(home.begun, isEmpty);
  });

  testWidgets('screen readers get Open channel on a row with one, and only there', (tester) async {
    _phone(tester);
    final semantics = tester.ensureSemantics();
    final home = _Home();
    await tester.pumpWidget(home.build());

    final open = find.semantics.byPredicate(
      (node) =>
          node.getSemanticsData().customSemanticsActionIds?.any(
            (id) => CustomSemanticsAction.getAction(id)?.label == 'Open channel',
          ) ??
          false,
    );
    expect(open, findsOneWidget, reason: 'nails has a channel, datfit has none');

    final id = CustomSemanticsAction.getIdentifier(const CustomSemanticsAction(label: 'Open channel'));
    tester.semantics.performAction(open, SemanticsAction.customAction, args: id);
    expect(home.opening, ['nails']);
    semantics.dispose();
  });

  testWidgets('the first channel row slides once to show the swipe, and says it did', (tester) async {
    _phone(tester);
    final home = _Home(nudge: true);
    await tester.pumpWidget(home.build());
    final rest = tester.getTopLeft(find.text('nails')).dx;

    await tester.pump(const Duration(milliseconds: 700));
    await tester.pump(const Duration(milliseconds: 150));
    expect(tester.getTopLeft(find.text('nails')).dx, lessThan(rest - 10), reason: 'on its way 28px left');
    expect(tester.getTopLeft(find.text('datfit')).dx, closeTo(rest, 0.5), reason: 'only that row');
    expect(home.nudged, 0, reason: 'said once the slide has ended, so the rebuild it causes cannot cut it off');
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text('nails')).dx, closeTo(rest, 0.5), reason: 'and back');
    expect(home.nudged, 1);
  });

  testWidgets('no nudge once it has been shown, and none under reduced motion', (tester) async {
    _phone(tester);
    final home = _Home();
    await tester.pumpWidget(home.build());
    await tester.pump(const Duration(seconds: 2));
    expect(home.nudged, 0);

    tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    final still = _Home(nudge: true);
    await tester.pumpWidget(still.build());
    await tester.pump(const Duration(seconds: 2));
    expect(still.nudged, 0);
  });
}
