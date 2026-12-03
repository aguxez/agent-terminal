import 'dart:typed_data';

import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/agent_peek.dart';
import 'package:agent_terminal/screens/question_block.dart';
import 'package:agent_terminal/screens/receiver_line.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:at_native/at_native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/arrival.dart';
import 'support/frame.dart';
import 'support/screen_helpers.dart';

/// The terminal on the group model (decisions CH, CK, CN).
Map<String, Object?> _pane(String id, String harness, {Map<String, Object?>? member, String status = 'idle'}) => {
      'id': id,
      'tab': 1,
      'kind': {'kind': 'agent', 'harness': {'name': harness}, 'status': status, 'completion_seq': 0, 'state_change_seq': 1},
      'title': 'Reminder email',
      'size': null,
      'seen': true,
      'member': ?member,
    };

AppState _on(AppState state, Map<String, Object?> line) => reduce(state, ServerEvent(ServerMsg.fromJson(line)));

AppState _state({String workerStatus = 'idle'}) => reduce(
      _on(const AppState(), {
        'type': 'fleet',
        'revision': 1,
        'workspaces': [
          {
            'id': 'w1',
            'label': 'nails',
            'repo': 'nails',
            'linked_worktree': false,
            'panes': [
              _pane('lead', 'hermes', member: {'lead': true, 'goal': '23'}),
              _pane('worker', 'codex', member: {'worker_of': '25', 'goal': '23', 'tells': 'lead'}, status: workerStatus),
              _pane('loose', 'claude'),
              {'id': 'shell', 'tab': 2, 'kind': {'kind': 'shell'}, 'title': '', 'size': null, 'seen': true},
            ],
          },
        ],
      }),
      ConnectionEvent(Connection.live),
    );

AppState _turns(AppState state, List<Map<String, Object?>> turns) =>
    _on(state, {'type': 'turns', 'pane': 'worker', 'from': 0, 'turns': turns});

Map<String, Object?> _you(String text, int at) => {'kind': 'you', 'text': text, 'at': at, 'answered': false, 'queued': false};

AppState _notice(AppState state, Map<String, Object?> heard, {String id = 'n1', String text = 'use sqlite', int at = 1000}) =>
    _on(state, {
      'type': 'lead_notice',
      'id': id,
      'pane': 'worker',
      'at': at,
      'text': text,
      'goal': '23',
      'task': '25',
      'lead': 'lead',
      'lead_name': 'hermes 01',
      'state': heard,
    });

class _Calls {
  final goals = <String>[];
  final told = <String>[];
  final answers = <Answer>[];
}

Widget _terminal(AppState state, _Calls calls, {String pane = 'worker', TerminalView view = TerminalView.zen}) {
  final link = FakeAtNative().openLink(LinkOptions(
    addr: '127.0.0.1:7322',
    serverKey: 'k',
    deviceKey: DeviceKey(pkcs8: Uint8List(32), publicKey: 'p'),
    clientId: 'c',
    deviceName: 'Pixel',
  ));
  return frame(TerminalScreen(
    state: state,
    paneId: pane,
    native: FakeAtNative(),
    initialView: view,
    openRaw: (_) async => link.openSession(argv: const ['mirror'], tag: 'pane:$pane', cols: 100, rows: 40),
    onSend: (_) => true,
    onResend: (_) {},
    onDelete: (_) {},
    onAnswer: calls.answers.add,
    onStop: () {},
    onBack: () {},
    onRetry: () {},
    onSwitch: (_) {},
    onOpenGoal: calls.goals.add,
    onTellLead: calls.told.add,
  ));
}

Finder get _receiver => find.byType(ReceiverLine);

String _said(WidgetTester tester) => tester.widget<ReceiverLine>(_receiver).receiver.words;

void main() {
  testWidgets("the head names the goal as a chip that opens it, for a worker and for its lead", (tester) async {
    phone(tester);
    final calls = _Calls();
    for (final pane in ['worker', 'lead']) {
      await tester.pumpWidget(_terminal(_state(), calls, pane: pane));
      await tester.pumpAndSettle();
      await tester.tap(find.text('#23 ›'));
    }
    expect(calls.goals, ['23', '23']);
    await tester.pumpWidget(_terminal(_state(), calls, pane: 'loose'));
    await tester.pumpAndSettle();
    expect(find.text('#23 ›'), findsNothing);
  });

  testWidgets('the box says who gets the message, and that a lead is told for its worker', (tester) async {
    phone(tester);
    Future<void> show(String pane) async {
      await tester.pumpWidget(_terminal(_state(), _Calls(), pane: pane));
      await tester.pumpAndSettle();
    }

    await show('worker');
    expect(_said(tester), "to codex 01 · hermes 01, #23's lead, is told");
    expect(tester.getRect(_receiver).bottom, lessThanOrEqualTo(tester.getRect(find.byType(TextField)).top));
    await show('lead');
    expect(_said(tester), 'to hermes 01');
    await show('loose');
    expect(_said(tester), 'to claude 01');
    await show('shell');
    expect(_receiver, findsNothing);
  });

  testWidgets('the raw box types past the host, so it never says a lead is told', (tester) async {
    phone(tester);
    await tester.pumpWidget(_terminal(_state(), _Calls(), view: TerminalView.raw));
    await tester.pumpAndSettle();
    expect(_said(tester), 'to codex 01');
  });

  testWidgets('under your message: nothing while the lead is being told, then that it was', (tester) async {
    phone(tester);
    final calls = _Calls();
    var state = promptSent(_state(), 'worker', 'use sqlite', 1000, id: 7);
    state = _notice(state, {'kind': 'telling'});
    await tester.pumpWidget(_terminal(state, calls));
    await tester.pumpAndSettle();
    expect(find.textContaining('told ·'), findsNothing);
    expect(find.text('hermes 01 was told'), findsNothing);

    await tester.pumpWidget(_terminal(_notice(state, {'kind': 'told'}), calls));
    await tester.pumpAndSettle();
    expect(find.text('hermes 01 was told'), findsOneWidget);

    // Stored by the harness, the line stays under the same words.
    final stored = _turns(_notice(state, {'kind': 'told'}), [_you('use sqlite', 1000)]);
    await tester.pumpWidget(_terminal(stored, calls));
    await tester.pumpAndSettle();
    expect(find.text('hermes 01 was told'), findsOneWidget);
    expect(
      tester.getRect(find.text('hermes 01 was told')).top,
      greaterThanOrEqualTo(tester.getRect(find.text('use sqlite')).bottom),
    );
  });

  testWidgets('a lead that was not told says so, and a tap tells it again', (tester) async {
    phone(tester);
    final calls = _Calls();
    final state = _notice(_turns(_state(), [_you('use sqlite', 1000)]), {'kind': 'failed', 'reason': 'no lead'});
    await tester.pumpWidget(_terminal(state, calls));
    await tester.pumpAndSettle();
    final line = find.text("hermes 01 wasn't told · retry");
    expect(tester.getSize(find.ancestor(of: line, matching: find.byType(ConstrainedBox)).first).height, greaterThanOrEqualTo(44));
    await tester.tap(line);
    expect(calls.told, ['n1']);

    await tester.pumpWidget(_terminal(reduce(state, ConnectionEvent(Connection.offline)), calls));
    await tester.pumpAndSettle();
    await tester.tap(line, warnIfMissed: false);
    expect(calls.told, ['n1'], reason: 'nothing to ask over while devbox is away');
  });

  testWidgets('a line arriving under your last message is followed to', (tester) async {
    phone(tester);
    final calls = _Calls();
    var state = _turns(_state(), [
      for (var i = 0; i < 30; i++) _you('message $i', 100 + i),
      _you('use sqlite', 1000),
    ]);
    await tester.pumpWidget(_terminal(state, calls));
    await tester.pumpAndSettle();
    state = _notice(state, {'kind': 'told'});
    await tester.pumpWidget(_terminal(state, calls));
    await tester.pumpAndSettle();
    final line = find.text('hermes 01 was told');
    expect(line, findsOneWidget);
    expect(tester.getRect(line).bottom, lessThanOrEqualTo(tester.getRect(_receiver).top));
  });

  testWidgets('a question is the one question block, answered from it', (tester) async {
    phone(tester);
    final calls = _Calls();
    final state = _on(_state(workerStatus: 'blocked'), {
      'type': 'asked',
      'pane': 'worker',
      'episode': 1,
      'text': 'Run this command?',
      'kind': {'kind': 'approve', 'command': 'npm test'},
    });
    await tester.pumpWidget(_terminal(state, calls));
    await tester.pumpAndSettle();
    expect(find.byType(QuestionBlock), findsOneWidget);
    expect(find.text('codex 01 asks'), findsOneWidget);
    expect(_receiver, findsNothing, reason: 'there is no box while it asks');
    await tester.tap(find.text('Allow'));
    expect(calls.answers, [const AllowAnswer()]);
    expect(find.byType(AgentPeek), findsNothing);
  });

  testWidgets('an unread question offers the raw view', (tester) async {
    phone(tester);
    final state = _on(_state(workerStatus: 'blocked'), {
      'type': 'asked',
      'pane': 'worker',
      'episode': 1,
      'text': '',
      'kind': {'kind': 'unreadable', 'tail': ['? › ']},
    });
    await tester.pumpWidget(_terminal(state, _Calls()));
    await tester.pumpAndSettle();
    expect(find.text("Its question couldn't be read."), findsOneWidget);
    await tester.tap(find.text('Show raw'));
    await tester.pumpAndSettle();
    expect(find.byType(QuestionBlock), findsNothing);
    expect(_said(tester), 'to codex 01');
  });

  group('a question taking another\'s place', () {
    // A batch of questions is walked inside one blocked episode.
    AppState asking(String command) => _on(_state(workerStatus: 'blocked'), {
          'type': 'asked',
          'pane': 'worker',
          'episode': 1,
          'text': 'Run $command?',
          'kind': {'kind': 'approve', 'command': command},
        });

    Future<void> allow(WidgetTester tester) => tester.tap(find.text('Allow'), warnIfMissed: false);

    Future<_Calls> open(WidgetTester tester, AppState state) async {
      phone(tester);
      final calls = _Calls();
      await tester.pumpWidget(_terminal(state, calls));
      await tester.pumpAndSettle();
      return calls;
    }

    testWidgets('comes out of a blur inside the same frame, deaf for a moment', (tester) async {
      final calls = await open(tester, asking('npm test'));
      expect(arrived(tester), isNull, reason: 'a terminal opened onto a question draws it plain');

      await tester.pumpWidget(_terminal(asking('npm publish'), calls));
      expect(find.text('Run npm test?'), findsNothing);
      expect(arrived(tester), 0);
      expect(frameAroundArrival, findsOneWidget);
      await allow(tester);

      await tester.pump(const Duration(milliseconds: 100));
      expect(arrived(tester), inExclusiveRange(0, 1));
      await tester.pump(const Duration(milliseconds: 150));
      expect(arrived(tester), 1);
      await allow(tester);
      expect(calls.answers, isEmpty);

      await tester.pump(const Duration(milliseconds: 20));
      await allow(tester);
      expect(calls.answers, [const AllowAnswer()]);
    });

    testWidgets('under reduced motion is there at once, still deaf for a moment', (tester) async {
      tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
      addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
      final calls = await open(tester, asking('npm test'));

      await tester.pumpWidget(_terminal(asking('npm publish'), calls));
      expect(arrived(tester), 1);
      await allow(tester);
      expect(calls.answers, isEmpty);

      await tester.pump(const Duration(milliseconds: 270));
      await allow(tester);
      expect(calls.answers, [const AllowAnswer()]);
    });

    testWidgets("the box giving way to a question, and coming back, stays as it was", (tester) async {
      final calls = await open(tester, _state(workerStatus: 'blocked'));
      expect(_receiver, findsOneWidget);

      await tester.pumpWidget(_terminal(asking('npm test'), calls));
      expect(arrived(tester), isNull);
      await allow(tester);
      expect(calls.answers, [const AllowAnswer()]);

      await tester.pumpWidget(_terminal(_state(workerStatus: 'blocked'), calls));
      expect(find.byType(QuestionBlock), findsNothing);
      expect(_receiver, findsOneWidget);

      await tester.pumpWidget(_terminal(asking('npm publish'), calls));
      expect(arrived(tester), isNull, reason: 'what came before the box is not what it takes the place of');
      await tester.pumpAndSettle();
    });
  });
}
