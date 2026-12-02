import 'package:agent_terminal/app_controller.dart';
import 'package:agent_terminal/design/pane.dart';
import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/pairing/pair_store.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/goal_view.dart';
import 'package:agent_terminal/screens/goal_menu.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/derive.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter/semantics.dart' show SemanticsAction;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/frame.dart';
import 'support/screen_helpers.dart';
import 'support/fake_gateway.dart';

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

AppState _apply(AppState state, String line) => reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(line))));

AppState _state({Connection connection = Connection.live}) {
  var state = _apply(const AppState(), _welcome);
  state = _apply(state, _fleet);
  state = _apply(state, _channel);
  return reduce(state, ConnectionEvent(connection));
}

ChannelGoal _goal(AppState state, String id) => goalIn(state, 'nails', id)!;

AppState _sent(AppState state) =>
    closeGoalSent(state, const GoalClose(request: 4, channel: 'nails', goal: '23'));

Widget _sheet(Widget child) =>
    frame(Align(alignment: Alignment.bottomCenter, child: SizedBox(width: 412, child: child)));

Widget _menu(AppState state, {VoidCallback? onClose, int startAt = 1}) =>
    _sheet(GoalMenu(state: state, goal: _goal(state, '23'), onClose: onClose ?? () {}, startAt: startAt));

Widget _screen(AppState state, ValueChanged<ChannelGoal> onGoalMenu, {String goal = '23'}) => frame(GoalScreen(
      state: state,
      workspaceId: 'w17',
      goalId: goal,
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
      onGoalMenu: onGoalMenu,
    ));

Finder _knob() => find.bySemanticsLabel('Close #23').last;

void main() {
  group("holding the goal's head (decision BP)", () {
    final head = find.text('Reminder email before each booking');

    testWidgets('opens its menu once, with one tick', (tester) async {
      phone(tester);
      final ticks = <Object?>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'HapticFeedback.vibrate') ticks.add(call.arguments);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      final held = <String>[];
      await tester.pumpWidget(_screen(_state(), (goal) => held.add(goal.id)));
      await tester.pumpAndSettle();
      await tester.longPress(head);
      await tester.pumpAndSettle();
      expect(held, ['23']);
      expect(ticks, ['HapticFeedbackType.selectionClick']);
    });

    testWidgets('a tap, an early lift and a drag open nothing', (tester) async {
      phone(tester);
      final held = <String>[];
      await tester.pumpWidget(_screen(_state(), (goal) => held.add(goal.id)));
      await tester.pumpAndSettle();
      await tester.tap(head);
      await tester.pumpAndSettle();
      final lifted = await tester.startGesture(tester.getCenter(head));
      await tester.pump(AtMotion.tHold ~/ 2);
      await lifted.up();
      await tester.pumpAndSettle();
      final moved = await tester.startGesture(tester.getCenter(head));
      await tester.pump(AtMotion.tHold ~/ 3);
      await moved.moveBy(const Offset(0, 30));
      await tester.pump(AtMotion.tHold);
      await moved.up();
      await tester.pumpAndSettle();
      expect(held, isEmpty);
    });

    testWidgets('a finished goal opens its menu too (decision BS)', (tester) async {
      phone(tester);
      final held = <String>[];
      await tester.pumpWidget(_screen(_state(), (goal) => held.add(goal.id), goal: '19'));
      await tester.pumpAndSettle();
      await tester.longPress(find.text('Review the deploy notes before Friday.').first);
      await tester.pumpAndSettle();
      expect(held, ['19']);
    });

    testWidgets('a screen reader long-presses the head for the menu', (tester) async {
      phone(tester);
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(_screen(_state(), (_) {}));
      await tester.pumpAndSettle();
      expect(tester.getSemantics(head).getSemanticsData().hasAction(SemanticsAction.longPress), isTrue);
      semantics.dispose();
    });

    testWidgets('the menu drags down by its grab bar', (tester) async {
      phone(tester);
      await tester.pumpWidget(frame(Builder(
        builder: (context) => TextButton(
          onPressed: () => atSheet<void>(
            context: context,
            backgroundColor: const Color(0x00000000),
            isScrollControlled: true,
            builder: (_) => GoalMenu(state: _state(), goal: _goal(_state(), '23'), onClose: () {}),
          ),
          child: const Text('open'),
        ),
      )));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      final top = tester.getTopLeft(find.byType(SheetSurface));
      await tester.dragFrom(Offset(206, top.dy + 12), const Offset(0, 300));
      await tester.pumpAndSettle();
      expect(find.byType(GoalMenu), findsNothing);
    });
  });

  group('the goal menu (decision BP)', () {
    testWidgets('the goal at the top and one row, Close goal', (tester) async {
      await tester.pumpWidget(_menu(_state()));
      await tester.pumpAndSettle();
      expect(find.text('#23 · Reminder email before each booking'), findsOneWidget);
      expect(find.text('Close goal'), findsOneWidget);
      expect(find.text('its lead stops; the goal reads canceled'), findsNothing);
      expect(find.text('›'), findsOneWidget);
    });

    testWidgets('a goal that is already over keeps Close goal, disabled, and says why', (tester) async {
      final state = _state();
      await tester.pumpWidget(_sheet(GoalMenu(state: state, goal: _goal(state, '19'), onClose: () {})));
      await tester.pumpAndSettle();
      expect(find.text('#19 is already done'), findsOneWidget);
      expect(find.text('its lead stops; the goal reads canceled'), findsNothing);
      await tester.tap(find.text('Close goal'));
      await tester.pumpAndSettle();
      expect(find.text('Close #19?'), findsNothing);
      await tester.pumpWidget(_sheet(GoalMenu(state: state, goal: _goal(state, '20'), onClose: () {})));
      expect(find.text('#20 is already canceled'), findsOneWidget);
    });

    testWidgets('closing asks for a slide, as Close workspace does', (tester) async {
      var commits = 0;
      await tester.pumpWidget(_menu(_state(), onClose: () => commits++));
      await tester.tap(find.text('Close goal'));
      await tester.pumpAndSettle();
      expect(find.text('Close #23?'), findsOneWidget);
      expect(find.text("// its lead stops. can't be undone."), findsOneWidget);
      expect(find.text('slide to close'), findsOneWidget);
      expect(find.text('#23 · Reminder email before each booking'), findsOneWidget);
      await tester.tap(_knob());
      await tester.pumpAndSettle();
      expect(commits, 0, reason: 'a tap is not a slide');
      await tester.drag(_knob(), const Offset(320, 0));
      await tester.pumpAndSettle();
      expect(commits, 1);

      await tester.tap(find.bySemanticsLabel('Back to #23'));
      await tester.pumpAndSettle();
      expect(find.text('Close goal'), findsOneWidget, reason: 'back returns to the menu');
    });

    testWidgets("in flight: closing …, and it can't be sent twice or left", (tester) async {
      var commits = 0;
      await tester.pumpWidget(_menu(_sent(_state()), onClose: () => commits++, startAt: 2));
      await tester.pumpAndSettle();
      expect(find.text('closing …'), findsOneWidget);
      await tester.drag(_knob(), const Offset(320, 0));
      await tester.tap(find.bySemanticsLabel('Back to #23'));
      await tester.pumpAndSettle();
      expect(commits, 0);
      expect(find.text('Close #23?'), findsOneWidget);
    });

    testWidgets("a refusal says the goal wasn't closed and why, and the slide tries again", (tester) async {
      var commits = 0;
      final refused = reduce(_sent(_state()), const ServerEvent(CloseGoalFailedMsg(request: 4, reason: 'goal #23 is already done')));
      await tester.pumpWidget(_menu(refused, onClose: () => commits++, startAt: 2));
      await tester.pumpAndSettle();
      expect(find.text("// #23 wasn't closed"), findsOneWidget);
      expect(find.text('goal #23 is already done'), findsOneWidget);
      expect(find.text('slide to close'), findsOneWidget);
      await tester.drag(_knob(), const Offset(320, 0));
      await tester.pumpAndSettle();
      expect(commits, 1);
    });

    testWidgets('a dropped link reads as a refusal, not as closed', (tester) async {
      final dropped = reduce(_sent(_state()), const ConnectionEvent(Connection.reconnecting));
      expect(dropped.closes['23']?.failure, 'the connection dropped');
      await tester.pumpWidget(_menu(dropped, startAt: 2));
      await tester.pumpAndSettle();
      expect(find.text("// #23 wasn't closed"), findsOneWidget);
      expect(find.text('the connection dropped'), findsOneWidget);
    });

    testWidgets('closed: the sheet goes, and the log says the rest', (tester) async {
      final state = ValueNotifier(_sent(_state()));
      addTearDown(state.dispose);
      await tester.pumpWidget(frame(Builder(
        builder: (context) => TextButton(
          onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
            builder: (_) => ValueListenableBuilder(
              valueListenable: state,
              builder: (_, now, _) => Material(child: GoalMenu(state: now, goal: _goal(now, '23'), onClose: () {}, startAt: 2)),
            ),
          )),
          child: const Text('open'),
        ),
      )));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.byType(GoalMenu), findsOneWidget);
      state.value = reduce(state.value, const ServerEvent(GoalClosedMsg(4)));
      await tester.pumpAndSettle();
      expect(find.byType(GoalMenu), findsNothing);
    });
  });

  test('a menu opens clean: an earlier refusal is forgotten, a close in flight is not', () {
    final refused = reduce(_sent(_state()), const ServerEvent(CloseGoalFailedMsg(request: 4, reason: 'no')));
    expect(goalCloseCleared(refused, '23').closes, isEmpty);
    final sent = _sent(_state());
    expect(goalCloseCleared(sent, '23').closes.keys, ['23']);
  });

  test('the controller sends close_goal for the goal and its channel', () async {
    final gw = await FakeGateway.start(welcomeLine: _welcome, fleetLine: _fleet);
    final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
    final controller = AppController(
      native: native,
      pairStore: MemoryPairStore(pairing(gw.port)),
      settingsStore: MemorySettingsStore(),
    );
    await controller.boot();
    await until(() => controller.state.connection == Connection.live && controller.state.hasFleet);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await until(() => controller.state.connection == Connection.live);
    expect(controller.closeGoal('nails', '23'), isTrue);
    await until(() => gw.received.whereType<CloseGoalMsg>().isNotEmpty);
    final sent = gw.received.whereType<CloseGoalMsg>().single;
    expect((sent.channel, sent.goal), ('nails', '23'));
    expect(controller.state.closes['23']?.request, sent.request);
    controller.dispose();
    native.dispose();
    await gw.stop();
  });

  test('a post the host never answers reads unconfirmed, and its resend goes out as a new one', () async {
    final gw = await FakeGateway.start(welcomeLine: _welcome, fleetLine: _fleet);
    final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
    final controller = AppController(
      native: native,
      pairStore: MemoryPairStore(pairing(gw.port)),
      settingsStore: MemorySettingsStore(),
      postPatience: const Duration(milliseconds: 100),
    );
    await controller.boot();
    await until(() => controller.state.connection == Connection.live && controller.state.hasFleet);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await until(() => controller.state.connection == Connection.live);
    expect(controller.post('nails', 'Ship it.'), isTrue);
    await until(() => gw.received.whereType<PostMsg>().isNotEmpty);
    expect(controller.state.posts.values.single.delivery, Delivery.sending);
    await until(() => controller.state.posts.values.single.delivery == Delivery.unconfirmed);

    controller.retryPost(controller.state.posts.values.single);
    await until(() => gw.received.whereType<PostMsg>().length == 2);
    expect(controller.state.posts.values.single.delivery, Delivery.sending);
    controller.dispose();
    native.dispose();
    await gw.stop();
  });
}
