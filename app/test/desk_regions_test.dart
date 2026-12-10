import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:redil/proto/messages.dart';
import 'package:redil/screens/desktop/desk_pane.dart';
import 'package:redil/screens/desktop/desk_physics.dart';
import 'package:redil/screens/desktop/desk_rail.dart';
import 'package:redil/state/app_state.dart';

GoalSummary goal(String id, {List<int> asked = const []}) => GoalSummary(
      id: id,
      title: 'goal $id',
      state: asked.isEmpty ? TaskState.working : TaskState.blocked,
      done: 0,
      tasks: 0,
      questions: [
        for (final at in asked) GoalQuestion(task: '$id.$at', by: const YouAuthor(), text: 'why $id', at: at),
      ],
    );

Workspace workspace(String id, List<GoalSummary> goals) => Workspace(
      id: id,
      label: 'ws $id',
      repo: null,
      linkedWorktree: false,
      path: '/home/x/$id',
      panes: const [],
      channel: ChannelSummary(id: 'c$id', onHold: 0, inPlay: goals.length, goals: goals),
    );

AppState fleet(List<Workspace> workspaces) =>
    AppState(fleetKnown: true, host: 'devbox', session: 'pi', workspaces: workspaces);

final asking = fleet([
  workspace('a', [goal('1', asked: [20]), goal('2', asked: [10]), goal('3')]),
  workspace('b', [goal('4')]),
]);
final answered = fleet([
  workspace('a', [goal('1'), goal('2'), goal('3')]),
  workspace('b', [goal('4')]),
]);

final class Calls {
  final log = <String>[];
}

class Rail extends StatefulWidget {
  const Rail({required this.calls, required this.state, this.collapsed = false, super.key});

  final Calls calls;
  final AppState state;
  final bool collapsed;

  @override
  State<Rail> createState() => RailState();
}

class RailState extends State<Rail> {
  late bool collapsed = widget.collapsed;
  late AppState state = widget.state;
  String selected = 'a';

  void show(AppState next) => setState(() => state = next);

  @override
  Widget build(BuildContext context) {
    final log = widget.calls.log;
    return Align(
      alignment: Alignment.centerLeft,
      child: DeskRail(
        state: state,
        selectedWorkspaceId: selected,
        openPane: null,
        collapsed: collapsed,
        width: collapsed ? deskRailMin : deskRailMax,
        focusedItemKey: null,
        onSelectWorkspace: (id) => setState(() => selected = id),
        onOpenGoal: (ws, goal, {required pointer}) => log.add('goal $ws $goal $pointer'),
        onOpenOldestAsk: (ws, goal, task, {required pointer}) => log.add('ask $ws $goal $task $pointer'),
        onSearch: ({initialQuery = ''}) => log.add('search $initialQuery'),
        onToggleRail: () => setState(() => collapsed = !collapsed),
        onNextNeed: ({required pointer}) => log.add('next $pointer'),
        onOpenKeys: () => log.add('keys'),
        onOpenSettings: ({required pointer}) => log.add('settings $pointer'),
        onSessionMenu: (anchor, {required fromKeyboard}) => log.add('session $fromKeyboard'),
        onWorkspaceContextMenu: (ws, at, {required fromKeyboard}) => log.add('menu ${ws.id} $fromKeyboard'),
        onGoalContextMenu: (ws, goal, at, {required fromKeyboard}) => log.add('goalmenu ${goal.id} $fromKeyboard'),
        onDragRailEnd: ({required collapsed}) => setState(() => this.collapsed = collapsed),
      ),
    );
  }
}

class Pane extends StatefulWidget {
  const Pane({super.key});

  @override
  State<Pane> createState() => PaneState();
}

class PaneState extends State<Pane> {
  bool open = true;
  bool byPointer = false;
  double width = 400;
  int closed = 0;

  void set({required bool open, required bool pointer}) => setState(() {
        this.open = open;
        byPointer = pointer;
      });

  @override
  Widget build(BuildContext context) => Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          DeskPaneContainer(
            open: open,
            byPointer: byPointer,
            width: width,
            maxWidth: 600,
            focus: false,
            accentPrefix: 'redil',
            rest: '#1 goal',
            onWidthChanged: (next) => setState(() => width = next),
            onResetWidth: () => setState(() => width = 420),
            onToggleFocus: () {},
            onClose: ({required pointer}) => set(open: false, pointer: pointer),
            onClosed: () {
              closed++;
              set(open: false, pointer: false);
            },
            child: const Text('body'),
          ),
        ],
      );
}

Future<void> pump(WidgetTester tester, Widget child, {bool still = false}) async {
  tester.view
    ..physicalSize = const Size(1200, 800)
    ..devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    builder: (context, inner) => MediaQuery(data: MediaQuery.of(context).copyWith(disableAnimations: still), child: inner!),
    home: child,
  ));
}

const slow = Duration(seconds: 2);

Finder byKey(String key) => find.byKey(Key(key));

double slide(WidgetTester tester) =>
    tester.widget<Transform>(byKey('desk-pane-slide')).transform.getTranslation().x;

double fade(WidgetTester tester) => tester.widget<Opacity>(byKey('desk-pane-fade')).opacity;

void main() {
  test('the rubber band gives less the further it is pulled', () {
    expect(deskRubber(0, 160), 0);
    expect(deskRubber(-5, 160), 0);
    expect(deskRubber(100, 160), closeTo(160 * 55 / 215, 1e-9));
    expect(deskRubber(10000, 160), lessThan(160));
  });

  test('the pane is dismissed by distance or by a flick', () {
    expect(deskPaneDismisses(offset: 161, width: 400, velocity: 0), isTrue);
    expect(deskPaneDismisses(offset: 160, width: 400, velocity: 0), isFalse);
    expect(deskPaneDismisses(offset: 9, width: 400, velocity: 501), isTrue);
    expect(deskPaneDismisses(offset: 8, width: 400, velocity: 900), isFalse);
    expect(deskPaneDismisses(offset: 9, width: 400, velocity: -900), isFalse);
  });

  test('the rail snaps by a flick, else by the middle', () {
    expect(deskRailSnapsOpen(width: 70, velocity: 401), isTrue);
    expect(deskRailSnapsOpen(width: 240, velocity: -401), isFalse);
    expect(deskRailSnapsOpen(width: 157, velocity: 100), isTrue);
    expect(deskRailSnapsOpen(width: 156, velocity: 0), isFalse);
  });

  test('the pane leaves the canvas its room', () {
    expect(deskPaneMaxWidth(1440, 248), 772);
    expect(deskPaneMaxWidth(2560, 248), deskPaneMaxCap);
    expect(deskPaneMaxWidth(1024, 248), deskPaneMin);
  });

  test('a pointer that stopped before lifting has no speed', () {
    final velocity = DeskVelocity()
      ..add(Duration.zero, 0)
      ..add(const Duration(milliseconds: 50), 50);
    expect(velocity.at(const Duration(milliseconds: 50)), 1000);
    expect(velocity.at(const Duration(milliseconds: 200)), 0);
  });

  testWidgets('the full rail lists the selected workspace goals; marks do not', (tester) async {
    final calls = Calls();
    await pump(tester, Rail(calls: calls, state: asking));
    expect(find.text('// workspaces'), findsOneWidget);
    expect(find.text('goal 3'), findsOneWidget);
    expect(find.text('goal 4'), findsNothing);
    expect(find.text('2 need you · next'), findsOneWidget);
    expect(tester.getSize(find.byType(DeskRail)).width, deskRailMax);

    await tester.tap(byKey('desk-ws-b'));
    await tester.pumpAndSettle();
    expect(find.text('goal 4'), findsOneWidget);
    expect(find.text('goal 3'), findsNothing);
    await tester.tap(byKey('desk-goal-b-4'));
    expect(calls.log, ['goal b 4 true']);

    await tester.tap(byKey('desk-rail-toggle'));
    await tester.pumpAndSettle();
    expect(find.text('// workspaces'), findsNothing);
    expect(find.text('goal 4'), findsNothing);
    expect(find.text('ws'), findsNWidgets(2));
    expect(tester.getSize(find.byType(DeskRail)).width, deskRailMin);
  });

  testWidgets('the yellow square answers the oldest question', (tester) async {
    final calls = Calls();
    await pump(tester, Rail(calls: calls, state: asking));
    await tester.tap(byKey('desk-need-a'));
    expect(calls.log, ['ask a 2 2.10 true']);
  });

  testWidgets('the yellow drains once when the last question is answered', (tester) async {
    await pump(tester, Rail(calls: Calls(), state: asking));
    tester.state<RailState>(find.byType(Rail)).show(answered);
    await tester.pump();
    expect(byKey('desk-need-a'), findsOneWidget);
    expect(find.text('0 agents'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 300));
    expect(byKey('desk-need-a'), findsOneWidget);
    await tester.pumpAndSettle();
    expect(byKey('desk-need-a'), findsNothing);
    expect(find.text('0 agents'), findsNWidgets(2));
    expect(find.text('// nothing needs you'), findsOneWidget);
  });

  testWidgets('dragging the edge collapses and expands the rail', (tester) async {
    await pump(tester, Rail(calls: Calls(), state: asking));
    await tester.timedDrag(byKey('desk-rail-edge'), const Offset(-140, 0), slow);
    await tester.pumpAndSettle();
    expect(tester.state<RailState>(find.byType(Rail)).collapsed, isTrue);
    expect(tester.getSize(find.byType(DeskRail)).width, deskRailMin);

    await tester.timedDrag(byKey('desk-rail-edge'), const Offset(140, 0), slow);
    await tester.pumpAndSettle();
    expect(tester.state<RailState>(find.byType(Rail)).collapsed, isFalse);
    expect(tester.getSize(find.byType(DeskRail)).width, deskRailMax);

    await tester.timedDrag(byKey('desk-rail-edge'), const Offset(-40, 0), const Duration(milliseconds: 60));
    await tester.pumpAndSettle();
    expect(tester.state<RailState>(find.byType(Rail)).collapsed, isTrue, reason: 'a flick decides by direction');
  });

  testWidgets('the edge resists past either end and double-click toggles', (tester) async {
    await pump(tester, Rail(calls: Calls(), state: asking));
    final gesture = await tester.startGesture(tester.getCenter(byKey('desk-rail-edge')), kind: PointerDeviceKind.mouse);
    await gesture.moveBy(const Offset(100, 0));
    await tester.pump();
    expect(tester.getSize(find.byType(DeskRail)).width, closeTo(248 + deskRubber(100, 80), 0.01));
    await gesture.moveBy(const Offset(-500, 0));
    await tester.pump();
    expect(tester.getSize(find.byType(DeskRail)).width, closeTo(64 - deskRubber(64 + 400 - 248, 40), 0.01));
    expect(tester.takeException(), isNull);
    await gesture.moveBy(const Offset(400, 0));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(DeskRail)).width, deskRailMax);

    await tester.tap(byKey('desk-rail-edge'));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(byKey('desk-rail-edge'));
    await tester.pumpAndSettle();
    expect(tester.state<RailState>(find.byType(Rail)).collapsed, isTrue);
  });

  testWidgets('a right click opens the context menu', (tester) async {
    final calls = Calls();
    await pump(tester, Rail(calls: calls, state: asking));
    await tester.tap(byKey('desk-ws-a'), buttons: kSecondaryButton);
    await tester.tap(byKey('desk-goal-a-3'), buttons: kSecondaryButton);
    expect(calls.log, ['menu a false', 'goalmenu 3 false']);
  });

  testWidgets('the seam widens, narrows and resets', (tester) async {
    await pump(tester, const Pane());
    final state = tester.state<PaneState>(find.byType(Pane));
    await tester.timedDrag(byKey('desk-pane-seam'), const Offset(-100, 0), slow);
    await tester.pumpAndSettle();
    expect(state.width, 500);
    await tester.timedDrag(byKey('desk-pane-seam'), const Offset(60, 0), slow);
    await tester.pumpAndSettle();
    expect(state.width, 440);
    await tester.tap(byKey('desk-pane-seam'));
    await tester.pump(const Duration(milliseconds: 60));
    await tester.tap(byKey('desk-pane-seam'));
    await tester.pumpAndSettle();
    expect(state.width, 420);
  });

  testWidgets('past the widest the pane moves instead of growing, then springs back', (tester) async {
    await pump(tester, const Pane());
    final state = tester.state<PaneState>(find.byType(Pane));
    final gesture = await tester.startGesture(tester.getCenter(byKey('desk-pane-seam')));
    await gesture.moveBy(const Offset(-300, 0));
    await tester.pump();
    expect(state.width, 600);
    expect(slide(tester), closeTo(-deskRubber(100, 160), 0.01));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(slide(tester), 0);
  });

  testWidgets('the seam dragged past the narrowest dismisses the pane', (tester) async {
    await pump(tester, const Pane());
    final state = tester.state<PaneState>(find.byType(Pane));
    final gesture = await tester.startGesture(tester.getCenter(byKey('desk-pane-seam')));
    await gesture.moveBy(const Offset(240, 0));
    await tester.pump();
    expect(state.width, deskPaneMin);
    expect(slide(tester), 200);
    expect(fade(tester), closeTo(1 - 200 / 360 * 0.6, 0.01));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(state.closed, 1);
    expect(find.text('body'), findsNothing);
  });

  testWidgets('the head dismisses past 40% and snaps back under it', (tester) async {
    await pump(tester, const Pane());
    final state = tester.state<PaneState>(find.byType(Pane));
    final head = tester.getTopLeft(byKey('desk-pane-head')) + const Offset(60, 20);

    await tester.timedDragFrom(head, const Offset(120, 0), slow);
    await tester.pumpAndSettle();
    expect(state.closed, 0);
    expect(slide(tester), 0);

    await tester.timedDragFrom(head, const Offset(30, 80), slow);
    await tester.pumpAndSettle();
    expect(slide(tester), 0, reason: 'a vertical start is not the pane\'s');

    await tester.timedDragFrom(head, const Offset(200, 0), slow);
    await tester.pumpAndSettle();
    expect(state.closed, 1);
    expect(find.text('body'), findsNothing);
  });

  testWidgets('a flick on the head dismisses, and a spring can be caught', (tester) async {
    await pump(tester, const Pane());
    final state = tester.state<PaneState>(find.byType(Pane));
    final head = tester.getTopLeft(byKey('desk-pane-head')) + const Offset(60, 20);
    await tester.timedDragFrom(head, const Offset(60, 0), const Duration(milliseconds: 60));
    await tester.pump(const Duration(milliseconds: 16));
    final caught = await tester.startGesture(head + const Offset(80, 0));
    final held = slide(tester);
    await tester.pump(const Duration(milliseconds: 500));
    expect(slide(tester), held);
    await caught.moveBy(Offset(-held, 0));
    await tester.pump(const Duration(milliseconds: 100));
    await caught.up(timeStamp: const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(state.closed, 0);

    await tester.timedDragFrom(head, const Offset(60, 0), const Duration(milliseconds: 60));
    await tester.pumpAndSettle();
    expect(state.closed, 1);
  });

  testWidgets('a trackpad swipe right tracks the fingers and dismisses', (tester) async {
    await pump(tester, const Pane());
    final state = tester.state<PaneState>(find.byType(Pane));
    final pointer = TestPointer(7, PointerDeviceKind.trackpad);
    final at = tester.getCenter(find.byType(DeskPaneContainer));
    await tester.sendEventToBinding(pointer.panZoomStart(at));
    await tester.sendEventToBinding(pointer.panZoomUpdate(at, pan: const Offset(200, 0), timeStamp: slow));
    await tester.pump();
    expect(slide(tester), 200);
    await tester.sendEventToBinding(pointer.panZoomEnd(timeStamp: slow * 2));
    await tester.pumpAndSettle();
    expect(state.closed, 1);
  });

  testWidgets('horizontal scroll events push the pane and it settles back', (tester) async {
    await pump(tester, const Pane());
    final state = tester.state<PaneState>(find.byType(Pane));
    final pointer = TestPointer(8, PointerDeviceKind.mouse)..hover(tester.getCenter(find.byType(DeskPaneContainer)));
    await tester.sendEventToBinding(pointer.scroll(const Offset(-50, 0)));
    await tester.pump();
    expect(slide(tester), 50);
    await tester.pump(const Duration(milliseconds: 130));
    await tester.pumpAndSettle();
    expect(slide(tester), 0);
    expect(state.closed, 0);
  });

  testWidgets('a pointer animates the pane in and out; the keyboard does not', (tester) async {
    await pump(tester, const Pane());
    final state = tester.state<PaneState>(find.byType(Pane));

    state.set(open: false, pointer: false);
    await tester.pump();
    expect(find.text('body'), findsNothing);
    state.set(open: true, pointer: false);
    await tester.pump();
    expect((slide(tester), fade(tester)), (0.0, 1.0));

    await tester.tap(byKey('desk-pane-close'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.text('body'), findsOneWidget);
    expect(slide(tester), greaterThan(0));
    expect(fade(tester), lessThan(1));

    state.set(open: true, pointer: true);
    await tester.pump();
    expect((slide(tester), fade(tester)), (0.0, 1.0), reason: 'caught mid-exit');

    await tester.tap(byKey('desk-pane-close'));
    await tester.pumpAndSettle();
    expect(find.text('body'), findsNothing);

    state.set(open: true, pointer: true);
    await tester.pump();
    expect((slide(tester), fade(tester)), (12.0, 0.0));
    await tester.pumpAndSettle();
    expect((slide(tester), fade(tester)), (0.0, 1.0));
  });

  testWidgets('reduced motion fades without moving and drags land at once', (tester) async {
    await pump(tester, const Pane(), still: true);
    final state = tester.state<PaneState>(find.byType(Pane));
    state.set(open: false, pointer: false);
    await tester.pump();
    state.set(open: true, pointer: true);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(slide(tester), 0);
    expect(fade(tester), inExclusiveRange(0, 1));
    await tester.pumpAndSettle();

    final head = tester.getTopLeft(byKey('desk-pane-head')) + const Offset(60, 20);
    await tester.timedDragFrom(head, const Offset(200, 0), slow);
    await tester.pump();
    expect(state.closed, 1);
  });
}
