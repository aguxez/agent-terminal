import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:redil/design/tokens.dart';
import 'package:redil/proto/json.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/screens/canvas/canvas_gesture.dart';
import 'package:redil/screens/canvas/canvas_hold_ring.dart';
import 'package:redil/screens/workspace_view.dart';
import 'package:redil/state/app_state.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _fleet = '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[{"id":"w17:p1","tab":1,'
    '"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working","completion_seq":1,'
    '"state_change_seq":1},"title":"Lead","size":{"cols":120,"rows":40},"seen":false,"member":{"lead":true}}],'
    '"channel":{"id":"nails","on_hold":0,"in_play":1,"goals":[]}}]}';

final _log = jsonEncode({
  'type': 'channel',
  'channel': 'nails',
  'from': 0,
  'start': true,
  'entries': [
    {
      'kind': 'goal',
      'id': '23',
      'by': {'kind': 'you'},
      'at': 1795340023,
      'text': 'Reminder email before each booking',
      'state': 'working',
      'tasks': 0,
      'lead': {'kind': 'agent', 'pane': 'w17:p1', 'profile': 'hermes'},
    },
  ],
});

final _canvas = jsonEncode({
  'type': 'canvas',
  'channel': 'nails',
  'canvas': {
    'goals': <Object?>[],
    'notes': <Object?>[],
    'thoughts': <Object?>[],
  },
});

AppState _liveState() {
  var state = reduce(const AppState(), const ConnectionEvent(Connection.live));
  for (final raw in [_welcome, _fleet, _log, _canvas]) {
    state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(raw))));
  }
  return state;
}

void main() {
  group('CanvasGesture two-finger 1s hold', () {
    Future<void> pumpGesture(
      WidgetTester tester, {
      required ValueChanged<Offset> onArm,
      required VoidCallback onCancel,
      required ValueChanged<Offset> onHold,
      void Function(Offset focal, double spread)? onMove,
      void Function(Offset focal, Offset velocity, bool kept)? onRelease,
      bool enabled = true,
    }) async {
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: SizedBox(
            width: 400,
            height: 600,
            child: RawGestureDetector(
              behavior: HitTestBehavior.opaque,
              gestures: <Type, GestureRecognizerFactory>{
                CanvasGesture: GestureRecognizerFactoryWithHandlers<CanvasGesture>(
                  CanvasGesture.new,
                  (gesture) => gesture
                    ..hold = AtMotion.tHold
                    ..canTwoFingerHold = (() => enabled)
                    ..onTwoFingerArm = onArm
                    ..onTwoFingerCancel = onCancel
                    ..onTwoFingerHold = onHold
                    ..onMove = onMove ?? (_, _) {}
                    ..onRelease = onRelease ?? (_, _, _) {},
                ),
              },
              child: const SizedBox.expand(),
            ),
          ),
        ),
      );
    }

    testWidgets('arms at tHold and fires at 1 second without panning', (tester) async {
      Offset? armedAt;
      var cancelled = 0;
      Offset? firedAt;
      var moved = 0;
      var released = 0;

      await pumpGesture(
        tester,
        onArm: (at) => armedAt = at,
        onCancel: () => cancelled++,
        onHold: (at) => firedAt = at,
        onMove: (_, _) => moved++,
        onRelease: (_, _, _) => released++,
      );

      final f1 = await tester.startGesture(const Offset(120, 200));
      final f2 = await tester.startGesture(const Offset(240, 200));

      await tester.pump(const Duration(milliseconds: 400));
      expect(armedAt, isNull);
      expect(firedAt, isNull);

      await tester.pump(const Duration(milliseconds: 100));
      expect(armedAt, const Offset(180, 200));
      expect(firedAt, isNull);

      await tester.pump(const Duration(milliseconds: 450));
      expect(firedAt, isNull);

      await tester.pump(const Duration(milliseconds: 100));
      expect(firedAt, const Offset(180, 200));
      expect(cancelled, 0);

      // Moving or lifting after it fires must not pan or fling the canvas.
      await f1.moveBy(const Offset(40, 0));
      await f2.moveBy(const Offset(40, 0));
      await f1.up();
      await f2.up();
      await tester.pump();
      expect(moved, 0);
      expect(released, 0);
    });

    testWidgets('moving past slop cancels the hold and pinches instead', (tester) async {
      var armed = 0;
      var cancelled = 0;
      var fired = 0;
      var moved = 0;

      await pumpGesture(
        tester,
        onArm: (_) => armed++,
        onCancel: () => cancelled++,
        onHold: (_) => fired++,
        onMove: (_, _) => moved++,
      );

      final f1 = await tester.startGesture(const Offset(120, 200));
      final f2 = await tester.startGesture(const Offset(240, 200));

      await tester.pump(const Duration(milliseconds: 500));
      expect(armed, 1);

      await f2.moveBy(const Offset(30, 0));
      await tester.pump(const Duration(milliseconds: 600));
      expect(cancelled, 1);
      expect(fired, 0);
      expect(moved, greaterThan(0));

      await f1.up();
      await f2.up();
    });

    testWidgets('lifting a finger before 1 second cancels without firing', (tester) async {
      var cancelled = 0;
      var fired = 0;

      await pumpGesture(
        tester,
        onArm: (_) {},
        onCancel: () => cancelled++,
        onHold: (_) => fired++,
      );

      final f1 = await tester.startGesture(const Offset(120, 200));
      final f2 = await tester.startGesture(const Offset(240, 200));

      await tester.pump(const Duration(milliseconds: 500));
      await f2.up();
      await tester.pump(const Duration(milliseconds: 700));
      expect(cancelled, 1);
      expect(fired, 0);

      await f1.up();
    });

    testWidgets('a third finger cancels the two-finger hold', (tester) async {
      var cancelled = 0;
      var fired = 0;

      await pumpGesture(
        tester,
        onArm: (_) {},
        onCancel: () => cancelled++,
        onHold: (_) => fired++,
      );

      final f1 = await tester.startGesture(const Offset(120, 200));
      final f2 = await tester.startGesture(const Offset(240, 200));
      await tester.pump(const Duration(milliseconds: 500));

      final f3 = await tester.startGesture(const Offset(180, 300));
      await tester.pump(const Duration(milliseconds: 700));
      expect(cancelled, 1);
      expect(fired, 0);

      await f1.up();
      await f2.up();
      await f3.up();
    });

    testWidgets('a second finger added while already panning does not trigger two-finger hold', (tester) async {
      var armed = 0;
      var fired = 0;

      await pumpGesture(
        tester,
        onArm: (_) => armed++,
        onCancel: () {},
        onHold: (_) => fired++,
      );

      final f1 = await tester.startGesture(const Offset(120, 200));
      await f1.moveBy(const Offset(30, 0));
      final f2 = await tester.startGesture(const Offset(240, 200));
      await tester.pump(const Duration(milliseconds: 1200));
      expect(armed, 0);
      expect(fired, 0);

      await f1.up();
      await f2.up();
    });
  });

  group('WorkspaceScreen two-finger lead session', () {
    testWidgets('holding two fingers for 1s starts lead, shows progress, and opens started pane', (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var state = _liveState();
      var startCalls = 0;
      String? openedPane;
      late StateSetter rebuild;

      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              return WorkspaceScreen(
                state: state,
                workspaceId: 'w17',
                onBack: () {},
                onOpenGoal: (_) {},
                onDecide: (_) => true,
                onCorrect: (_, _, _) => true,
                onOpenAgent: (_) {},
                onCanvasAgent: (_) {},
                onTerminate: (_, _) {},
                onOpenTerminal: (_) {},
                onWatch: (_) {},
                onUnwatch: (_) {},
                onPost: (_, _, {mentions = const [], terms, notes = const []}) => true,
                onRetryPost: (_) {},
                onDeletePost: (_) {},
                onRetry: () {},
                onStartLead: () {
                  startCalls++;
                  setState(() {
                    state = startRequested(state, const AgentStart(request: 7, workspace: 'w17', kind: 'codex'));
                  });
                  return 7;
                },
                onOpenStarted: (pane) => openedPane = pane,
                onClearStartNotes: () => setState(() => state = startNotesCleared(state)),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      final f1 = await tester.startGesture(const Offset(140, 420));
      final f2 = await tester.startGesture(const Offset(260, 420));

      // At 500ms (past tHold), HoldRing is visible and start has not fired yet.
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.byType(HoldRing), findsOneWidget);
      expect(startCalls, 0);

      // At 1000ms+, onStartLead fires and progress card shows.
      await tester.pump(const Duration(milliseconds: 550));
      expect(startCalls, 1);
      expect(find.text('// starting …'), findsOneWidget);

      await f1.up();
      await f2.up();
      await tester.pump();

      // Host answers Started -> WorkspaceScreen opens the new pane.
      rebuild(() {
        state = reduce(state, const ServerEvent(StartedMsg(request: 7, pane: 'w17:p9')));
      });
      await tester.pump();
      await tester.pump();
      expect(openedPane, 'w17:p9');
      expect(find.text('// starting …'), findsNothing);
    });

    testWidgets('start failure shows on canvas and dismisses on tap', (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      var state = _liveState();
      var cleared = 0;
      late StateSetter rebuild;

      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              return WorkspaceScreen(
                state: state,
                workspaceId: 'w17',
                onBack: () {},
                onOpenGoal: (_) {},
                onDecide: (_) => true,
                onCorrect: (_, _, _) => true,
                onOpenAgent: (_) {},
                onCanvasAgent: (_) {},
                onTerminate: (_, _) {},
                onOpenTerminal: (_) {},
                onWatch: (_) {},
                onUnwatch: (_) {},
                onPost: (_, _, {mentions = const [], terms, notes = const []}) => true,
                onRetryPost: (_) {},
                onDeletePost: (_) {},
                onRetry: () {},
                onStartLead: () {
                  setState(() {
                    state = startRequested(state, const AgentStart(request: 9, workspace: 'w17', kind: 'codex'));
                  });
                  return 9;
                },
                onOpenStarted: (_) {},
                onClearStartNotes: () {
                  cleared++;
                  setState(() => state = startNotesCleared(state));
                },
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      final f1 = await tester.startGesture(const Offset(140, 420));
      final f2 = await tester.startGesture(const Offset(260, 420));
      await tester.pump(const Duration(milliseconds: 1050));
      await f1.up();
      await f2.up();
      await tester.pump();

      rebuild(() {
        state = reduce(state, const ServerEvent(StartFailedMsg(request: 9, reason: 'no codex binary')));
      });
      await tester.pump();
      expect(find.text("// codex didn't start"), findsOneWidget);
      expect(find.text('no codex binary'), findsOneWidget);

      await tester.tap(find.text("// codex didn't start"));
      await tester.pump();
      expect(cleared, 1);
      expect(find.text("// codex didn't start"), findsNothing);
    });

    testWidgets('offline two-finger hold says offline and does not start', (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);

      final state = reduce(_liveState(), const ConnectionEvent(Connection.offline));
      var startCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: WorkspaceScreen(
            state: state,
            workspaceId: 'w17',
            onBack: () {},
            onOpenGoal: (_) {},
            onDecide: (_) => true,
            onCorrect: (_, _, _) => true,
            onOpenAgent: (_) {},
            onCanvasAgent: (_) {},
            onTerminate: (_, _) {},
            onOpenTerminal: (_) {},
            onWatch: (_) {},
            onUnwatch: (_) {},
            onPost: (_, _, {mentions = const [], terms, notes = const []}) => true,
            onRetryPost: (_) {},
            onDeletePost: (_) {},
            onRetry: () {},
            onStartLead: () {
              startCalls++;
              return 1;
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      final f1 = await tester.startGesture(const Offset(140, 420));
      final f2 = await tester.startGesture(const Offset(260, 420));
      await tester.pump(const Duration(milliseconds: 1050));
      await f1.up();
      await f2.up();
      await tester.pump();

      expect(startCalls, 0);
      expect(find.text('devbox is offline, so nothing can start'), findsOneWidget);
    });
  });

  test('RefusedMsg naming start_lead fails an in-flight start cleanly', () {
    var state = _liveState();
    state = startRequested(state, const AgentStart(request: 3, workspace: 'w17', kind: 'lead'));
    state = reduce(state, const ServerEvent(RefusedMsg('unknown variant `start_lead`')));
    expect(state.starting, isNull);
    expect(state.startFailure?.kind, 'lead');
    expect(state.startFailure?.reason, contains('start_lead'));
  });
}
