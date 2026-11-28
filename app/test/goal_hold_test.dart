import 'package:agent_terminal/design/pane.dart';
import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/screens/hold_ring.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/channel.dart';
import 'package:agent_terminal/screens/goal_menu.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/derive.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

/// nails: hermes 01 leads goal #23.
const _fleet = '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":['
    '{"id":"w17:p38","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working",'
    '"completion_seq":2,"state_change_seq":4},"title":"Lead","size":{"cols":120,"rows":40},"seen":true,"member":{"lead":true}}'
    '],"channel":{"id":"nails","on_hold":0,"in_play":1}}]}';

/// `app/channel.html?state=goalmenu`'s two kinds of goal line: #23 running, and
/// #19 and #20 over (done, canceled), which offer no menu.
const _channel = '{"type":"channel","channel":"nails","from":0,"entries":['
    '{"kind":"goal","id":"19","by":{"kind":"you"},"at":1795340000,"text":"Review the deploy notes before Friday.",'
    '"state":"done","tasks":1,"closed":{"by":"lead","name":"hermes 03"}},'
    '{"kind":"goal","id":"20","by":{"kind":"you"},"at":1795340010,"text":"Try the reminder at 09:00 instead of 24 h.",'
    '"state":"canceled","tasks":2,"closed":{"by":"you"}},'
    '{"kind":"goal","id":"23","by":{"kind":"you"},"at":1795340120,'
    r'"text":"Reminder email before each booking\nAdd a reminder email 24 hours before each booking starts.",'
    '"state":"working","tasks":4,"lead":{"kind":"agent","pane":"w17:p38","profile":"hermes"}}'
    ']}';

final _closedChannel = _channel.replaceFirst(
    '"state":"working","tasks":4,"lead":{"kind":"agent","pane":"w17:p38","profile":"hermes"}',
    '"state":"canceled","tasks":4,"closed":{"by":"you"}');

AppState _apply(AppState state, String line) => reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(line))));

AppState _state({Connection connection = Connection.live, bool closed = false}) {
  var state = _apply(const AppState(), _welcome);
  state = _apply(state, _fleet);
  state = _apply(state, closed ? _closedChannel : _channel);
  return reduce(state, ConnectionEvent(connection));
}

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

final _navigator = GlobalKey<NavigatorState>();

/// The channel with its goal menu as the app opens it: a sheet over the screen.
Widget _host(ValueNotifier<AppState> state) => MaterialApp(
      navigatorKey: _navigator,
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Material(
        color: AtColors.bg,
        child: ValueListenableBuilder<AppState>(
          valueListenable: state,
          builder: (_, now, _) => ChannelScreen(
            state: now,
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
            onGoalMenu: (goal) => atSheet<void>(
              context: _navigator.currentContext!,
              backgroundColor: const Color(0x00000000),
              isScrollControlled: true,
              builder: (_) => ValueListenableBuilder<AppState>(
                valueListenable: state,
                builder: (_, now, _) =>
                    GoalMenu(state: now, goal: goalIn(now, 'nails', goal.id) ?? goal, onClose: () {}),
              ),
            ),
          ),
        ),
      ),
    );

final _line23 = find.bySemanticsLabel('goal 23, 4 tasks, working, hermes 01');

Finder get _ring => find.descendant(of: find.byType(HoldRingView), matching: find.byType(CustomPaint));

/// Counts the haptic ticks the app asks the platform for.
List<MethodCall> _ticks(WidgetTester tester) {
  final ticks = <MethodCall>[];
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'HapticFeedback.vibrate') ticks.add(call);
    return null;
  });
  addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
  return ticks;
}

Future<ValueNotifier<AppState>> _open(WidgetTester tester, {bool closed = false}) async {
  _phone(tester);
  final state = ValueNotifier(_state(closed: closed));
  addTearDown(state.dispose);
  await tester.pumpWidget(_host(state));
  await tester.pumpAndSettle();
  return state;
}

Future<void> _focusLine(WidgetTester tester) async {
  for (var i = 0; i < 40 && FocusManager.instance.primaryFocus?.debugLabel != 'goal 23'; i++) {
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
  }
  expect(FocusManager.instance.primaryFocus?.debugLabel, 'goal 23');
}

void main() {
  group('holding a goal line (decision BS)', () {
    testWidgets("Home's ring fills over --t-hold, then the menu opens with one tick", (tester) async {
      final ticks = _ticks(tester);
      await _open(tester);
      final finger = await tester.startGesture(tester.getCenter(_line23));
      await tester.pump(const Duration(milliseconds: 60));
      expect(_ring, findsNothing, reason: 'a tap or the start of a scroll never shows it');
      await tester.pump(const Duration(milliseconds: 240));
      expect(_ring, findsWidgets);
      expect(find.byType(GoalMenu), findsNothing);
      await tester.pump(AtMotion.tHold);
      await tester.pumpAndSettle();
      expect(find.byType(GoalMenu), findsOneWidget);
      expect(ticks, hasLength(1));
      await finger.up();
      await tester.pumpAndSettle();
      expect(find.byType(GoalMenu), findsOneWidget);
    });

    testWidgets('an early lift cancels, and the ring goes', (tester) async {
      final ticks = _ticks(tester);
      await _open(tester);
      final finger = await tester.startGesture(tester.getCenter(_line23));
      await tester.pump(const Duration(milliseconds: 20));
      await tester.pump(const Duration(milliseconds: 280));
      expect(_ring, findsWidgets);
      await finger.up();
      await tester.pumpAndSettle();
      expect(find.byType(GoalMenu), findsNothing);
      expect(ticks, isEmpty);
      expect(_ring, findsNothing);
    });

    testWidgets('10px of movement cancels the hold', (tester) async {
      final ticks = _ticks(tester);
      await _open(tester);
      final finger = await tester.startGesture(tester.getCenter(_line23));
      await tester.pump(const Duration(milliseconds: 200));
      await finger.moveBy(const Offset(0, 12));
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.byType(GoalMenu), findsNothing);
      expect(ticks, isEmpty);
      await finger.up();
      await tester.pumpAndSettle();
      expect(_ring, findsNothing);
    });

    testWidgets('a tap opens the thread, with no ring', (tester) async {
      await _open(tester);
      await tester.tap(_line23);
      await tester.pumpAndSettle();
      expect(find.byType(GoalMenu), findsNothing);
      expect(find.text('nails › #23'), findsOneWidget);
      expect(find.text('Add a reminder email 24 hours before each booking starts.'), findsNothing);
      expect(_ring, findsNothing);
    });

    testWidgets('the context-menu key opens it; Escape closes it with focus back on the line', (tester) async {
      await _open(tester);
      await _focusLine(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu);
      await tester.pumpAndSettle();
      expect(find.byType(GoalMenu), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(GoalMenu), findsNothing);
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'goal 23');
    });

    testWidgets('the menu drags down by its grab bar', (tester) async {
      await _open(tester);
      await tester.longPress(_line23);
      await tester.pumpAndSettle();
      final top = tester.getTopLeft(find.byType(SheetSurface));
      await tester.dragFrom(Offset(206, top.dy + 12), const Offset(0, 300));
      await tester.pumpAndSettle();
      expect(find.byType(GoalMenu), findsNothing);
    });

    testWidgets('a goal already over opens a menu whose Close goal is disabled', (tester) async {
      await _open(tester);
      await tester.longPress(find.bySemanticsLabel('goal 19, 1 task, done'));
      await tester.pumpAndSettle();
      expect(find.text('#19 is already done'), findsOneWidget);
      expect(find.byType(GoalMenu), findsOneWidget);
    });
  });

  group('a close that lands (decision BS)', () {
    testWidgets('the sheet goes down, the line refills as canceled out of a 2px blur, the host says so', (tester) async {
      final state = await _open(tester);
      await tester.longPress(_line23);
      await tester.pumpAndSettle();
      state.value = _state(closed: true);
      await tester.pump();
      await tester.pump(AtMotion.tFade ~/ 3);
      final blurred = tester.widgetList<ImageFiltered>(find.byType(ImageFiltered)).where((f) => f.enabled);
      expect(blurred, isNotEmpty, reason: 'the line is mid-refill');
      await tester.pumpAndSettle();
      expect(find.byType(GoalMenu), findsNothing);
      expect(find.text('canceled'), findsWidgets);
      expect(find.text('you closed #23'), findsOneWidget);
      expect(tester.widgetList<ImageFiltered>(find.byType(ImageFiltered)).where((f) => f.enabled), isEmpty);
    });

    testWidgets('reduced motion refills at once', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      final state = await _open(tester);
      state.value = _state(closed: true);
      await tester.pump();
      expect(tester.widgetList<ImageFiltered>(find.byType(ImageFiltered)).where((f) => f.enabled), isEmpty);
      expect(find.text('you closed #23'), findsOneWidget);
    });

  });
}
