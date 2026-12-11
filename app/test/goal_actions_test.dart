import 'package:redil/app_controller.dart';
import 'package:redil/design/motion.dart';
import 'package:redil/design/tokens.dart';
import 'package:redil/native/fake_at_native.dart';
import 'package:redil/pairing/pair_store.dart';
import 'package:redil/proto/json.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/screens/goal_view.dart';
import 'package:redil/screens/canvas/goal_beside.dart';
import 'package:redil/screens/goal_actions.dart';
import 'package:redil/screens/hold_to_confirm.dart';
import 'package:redil/state/app_state.dart';
import 'package:redil/state/settings.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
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

/// #23 running, and #19 and #20 over (done, canceled).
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

AppState _sent(AppState state) =>
    closeGoalSent(state, const GoalClose(request: 4, channel: 'nails', goal: '23'));

/// The goal screen over a state the test can move, with what it asked.
class _Calls {
  final closed = <String>[];
  final cleared = <String>[];
  final terminals = <String>[];
  var back = 0;
}

Widget _screen(ValueNotifier<AppState> state, _Calls calls, {String goal = '23', bool still = false}) => frame(
      ValueListenableBuilder(
        valueListenable: state,
        builder: (context, now, _) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: still),
          child: _goalScreen(now, calls, goal: goal),
        ),
      ),
    );

Widget _goalScreen(AppState state, _Calls calls, {String goal = '23'}) => GoalScreen(
      state: state,
      workspaceId: 'w17',
      goalId: goal,
      onBack: () => calls.back++,
      onOpenAgent: (_) {},
      onOpenTerminal: (pane) => calls.terminals.add(pane.id),
      onWatch: (_) {},
      onUnwatch: (_) {},
      onPost: (_, _, {required thread, mentions = const [], media = const [], resume = false, agrees, hardline}) => true,
      onResume: (_, _) => true,
      onRetryPost: (_) {},
      onDeletePost: (_) {},
      onRetry: () {},
      onCloseGoal: (channel, goal) {
        calls.closed.add('$channel#$goal');
        return true;
      },
      onClearGoalClose: calls.cleared.add,
    );

Future<(ValueNotifier<AppState>, _Calls)> _mount(WidgetTester tester, {AppState? state, String goal = '23', bool still = false}) async {
  phone(tester);
  final held = ValueNotifier(state ?? _state());
  addTearDown(held.dispose);
  final calls = _Calls();
  await tester.pumpWidget(_screen(held, calls, goal: goal, still: still));
  await tester.pumpAndSettle();
  return (held, calls);
}

final _head = find.text('Reminder email before each booking');
final _button = find.byType(HoldToConfirm);

Future<void> _tapHead(WidgetTester tester) async {
  await tester.tap(_head);
  await tester.pumpAndSettle();
}

Future<void> _hold(WidgetTester tester, Duration time) async {
  final gesture = await tester.startGesture(tester.getCenter(_button));
  await tester.pump(time);
  await gesture.up();
  await tester.pumpAndSettle();
}

Future<void> _systemBack(WidgetTester tester) async {
  await tester.binding.handlePopRoute();
  await tester.pumpAndSettle();
}

void main() {
  group("the goal's head unfolds (decision CS)", () {
    testWidgets('a tap unfolds the actions and a second one folds them', (tester) async {
      final (_, calls) = await _mount(tester);
      expect(find.byType(GoalActions), findsNothing);

      await _tapHead(tester);
      expect(find.text('Open terminal'), findsOneWidget);
      expect(find.text('Hold to close goal'), findsWidgets);
      expect(find.text("// its lead stops. can't be undone."), findsOneWidget);
      expect(calls.cleared, isEmpty);

      await _tapHead(tester);
      expect(find.byType(GoalActions), findsNothing);
      expect(calls.cleared, ['23']);
    });

    testWidgets('a long press does nothing', (tester) async {
      await _mount(tester);
      final gesture = await tester.startGesture(tester.getCenter(_head));
      await tester.pump(AtMotion.tHold * 2);
      await gesture.moveBy(const Offset(0, 40));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(find.byType(GoalActions), findsNothing);
    });

    testWidgets('Back folds it before it leaves', (tester) async {
      await _mount(tester);
      await _tapHead(tester);
      await _systemBack(tester);
      expect(find.byType(GoalActions), findsNothing);
      expect(find.byType(GoalScreen), findsOneWidget);
    });

    testWidgets('beside the canvas, Back folds the head and keeps the goal', (tester) async {
      phone(tester);
      var closed = 0;
      final calls = _Calls();
      await tester.pumpWidget(frame(GoalBeside(canvas: const SizedBox(), goal: _goalScreen(_state(), calls), onClose: () => closed++)));
      await tester.pumpAndSettle();
      await _tapHead(tester);
      await _systemBack(tester);
      expect(find.byType(GoalActions), findsNothing);
      expect(closed, 0);
      await _systemBack(tester);
      expect(closed, 1);
    });

    testWidgets('unfolded, the actions take the tasks line\'s place', (tester) async {
      await _mount(tester);
      final planning = find.textContaining('is planning the tasks');
      expect(planning, findsOneWidget);
      await _tapHead(tester);
      expect(planning, findsNothing);
      await _tapHead(tester);
      expect(planning, findsOneWidget);
    });

    testWidgets('reduced motion folds at once', (tester) async {
      await _mount(tester, still: true);
      await tester.tap(_head);
      await tester.pump();
      expect(find.text('Open terminal'), findsOneWidget);
      await tester.tap(_head);
      await tester.pump();
      expect(find.byType(GoalActions), findsNothing);
    });

    testWidgets('a screen reader hears a button that expands', (tester) async {
      final semantics = tester.ensureSemantics();
      await _mount(tester);
      final node = find.bySemanticsLabel(RegExp('^Reminder email before each booking, '));
      expect(tester.getSemantics(node), isSemantics(isButton: true, hasExpandedState: true, isExpanded: false, hasTapAction: true));
      semantics.dispose();
    });

    testWidgets("Open terminal goes to the lead's", (tester) async {
      final (_, calls) = await _mount(tester);
      await _tapHead(tester);
      await tester.tap(find.text('Open terminal'));
      expect(calls.terminals, ['w17:p38']);
    });

    testWidgets('a finished goal has no terminal row and a disabled close that says why', (tester) async {
      final (_, calls) = await _mount(tester, goal: '19');
      await tester.tap(find.text('Review the deploy notes before Friday.').first);
      await tester.pumpAndSettle();
      expect(find.text('Open terminal'), findsNothing);
      expect(find.text('// #19 is already done'), findsOneWidget);
      await _hold(tester, tTerminate * 2);
      expect(calls.closed, isEmpty);
    });

    testWidgets('no lead terminal, no terminal row', (tester) async {
      var state = _apply(const AppState(), _welcome);
      state = _apply(state, _fleet.replaceFirst('"w17:p38"', '"w17:p99"'));
      state = reduce(_apply(state, _channel), const ConnectionEvent(Connection.live));
      await _mount(tester, state: state);
      await _tapHead(tester);
      expect(find.text('Open terminal'), findsNothing);
      expect(find.text('Hold to close goal'), findsWidgets);
    });
  });

  group('hold to close goal (decision CS)', () {
    testWidgets('a full hold closes once; an early lift does not', (tester) async {
      final (_, calls) = await _mount(tester);
      await _tapHead(tester);
      await tester.tap(_button);
      await _hold(tester, tTerminate ~/ 2);
      expect(calls.closed, isEmpty);
      await _hold(tester, tTerminate * 2);
      expect(calls.closed, ['nails#23']);
    });

    testWidgets('a hold that outlives the fold closes nothing', (tester) async {
      final (_, calls) = await _mount(tester);
      await _tapHead(tester);
      final gesture = await tester.startGesture(tester.getCenter(_button));
      await tester.pump(tTerminate ~/ 2);
      await tester.binding.handlePopRoute();
      await tester.pump(tTerminate);
      await gesture.up();
      await tester.pumpAndSettle();
      expect(calls.closed, isEmpty);
    });

    testWidgets("in flight: closing …, the goal reads canceled, and it can't be sent twice", (tester) async {
      final (state, calls) = await _mount(tester);
      await _tapHead(tester);
      state.value = viewOf(_sent(state.value));
      await tester.pumpAndSettle();
      expect(find.text('closing …'), findsWidgets);
      expect(find.text('canceled · lead hermes 01'), findsOneWidget);
      expect(find.text('Open terminal'), findsOneWidget);
      expect(find.text('// #23 is already canceled'), findsNothing);
      await _hold(tester, tTerminate * 2);
      expect(calls.closed, isEmpty);
    });

    testWidgets("a refusal says the goal wasn't closed and why, and it holds again", (tester) async {
      final (state, calls) = await _mount(tester);
      await _tapHead(tester);
      state.value = _sent(state.value);
      await tester.pumpAndSettle();
      state.value = reduce(state.value, const ServerEvent(CloseGoalFailedMsg(request: 4, reason: 'goal #23 is waiting')));
      await tester.pumpAndSettle();
      expect(find.text("// #23 wasn't closed"), findsOneWidget);
      expect(find.text('goal #23 is waiting'), findsOneWidget);
      await _hold(tester, tTerminate * 2);
      expect(calls.closed, ['nails#23']);
    });

    testWidgets('offline it is disabled and says it is reconnecting', (tester) async {
      final (_, calls) = await _mount(tester, state: _state(connection: Connection.reconnecting));
      await _tapHead(tester);
      expect(find.text('// reconnecting to devbox'), findsOneWidget);
      await _hold(tester, tTerminate * 2);
      expect(calls.closed, isEmpty);
    });

    testWidgets('a keyboard presses twice', (tester) async {
      final (_, calls) = await _mount(tester);
      await _tapHead(tester);
      Focus.of(tester.element(find.descendant(of: _button, matching: find.byType(Listener)).first)).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(find.text('Press again to close'), findsWidgets);
      expect(calls.closed, isEmpty);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(calls.closed, ['nails#23']);
    });
  });

  test('a head that folds forgets an earlier refusal, not a close in flight', () {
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
