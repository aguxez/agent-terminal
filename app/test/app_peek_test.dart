import 'dart:convert';
import 'dart:io';

import 'package:agent_terminal/app.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/pairing/pair_store.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screen_awake.dart';
import 'package:agent_terminal/screens/agent_peek.dart';
import 'package:agent_terminal/screens/goal_view.dart';
import 'package:agent_terminal/screens/hold_to_terminate.dart';
import 'package:agent_terminal/screens/pane_switcher.dart';
import 'package:agent_terminal/screens/strip_tile.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/screens/workspace_view.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_gateway.dart';
import 'support/screen_helpers.dart';

/// Decisions CH and CJ through the whole app: a tap on an agent is its peek,
/// and the terminal leads back up to its goal.
const _welcome = '{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

Map<String, Object?> _pane(String id, String harness, Map<String, Object?>? member, {String status = 'working'}) => {
      'id': id,
      'tab': 1,
      'kind': {'kind': 'agent', 'harness': {'name': harness}, 'status': status, 'completion_seq': 1, 'state_change_seq': 1},
      'title': 'Work on $id',
      'size': {'cols': 120, 'rows': 40},
      'seen': true,
      'member': ?member,
    };

const _lead = {'kind': 'agent', 'pane': 'w17:p1', 'profile': 'hermes'};

String _fleet({bool loose = true, bool waiting = false}) => jsonEncode({
      'type': 'fleet',
      'revision': loose ? 3 : 4,
      'workspaces': [
        {
          'id': 'w17',
          'label': 'nails',
          'repo': 'nails',
          'linked_worktree': false,
          'path': '/home/aguxez/workspace/nails',
          'panes': [
            _pane('w17:p1', 'hermes', {'lead': true, 'goal': '23'}),
            _pane('w17:p2', 'codex', {'worker_of': '25', 'goal': '23', 'tells': 'w17:p1'}),
            if (loose) _pane('w17:p3', 'claude', null, status: waiting ? 'blocked' : 'idle'),
          ],
          'channel': {
            'id': 'nails',
            'on_hold': 0,
            'in_play': 1,
            'goals': [
              {'id': '23', 'title': 'Reminder email', 'state': 'working', 'lead': _lead, 'done': 0, 'tasks': 1},
            ],
          },
        },
      ],
    });

final _channel = jsonEncode({
  'type': 'channel',
  'channel': 'nails',
  'from': 0,
  'start': true,
  'entries': [
    {'kind': 'goal', 'id': '23', 'by': {'kind': 'you'}, 'at': 1795340120, 'text': 'Reminder email', 'state': 'working', 'tasks': 1, 'lead': _lead},
  ],
});

const _asked = '{"type":"asked","pane":"w17:p3","episode":1,"text":"Run this command?","kind":{"kind":"approve","command":"npm test"}}';

final class _Light implements ScreenLight {
  @override
  Future<void> keepOn({required bool on}) async {}
}

final class _NoShade extends FlutterLocalNotificationsPlatform {}

void _stubPlugins(WidgetTester tester) {
  final messenger = tester.binding.defaultBinaryMessenger;
  final folder = Directory.systemTemp.createTempSync('app-peek-');
  const channels = ['com.llfbandit.app_links/messages', 'plugins.flutter.io/path_provider'];
  for (final channel in channels) {
    messenger.setMockMethodCallHandler(MethodChannel(channel), (_) async => folder.path);
  }
  messenger.setMockMethodCallHandler(const MethodChannel('com.fluttercandies/photo_manager'), (_) async => 0);
  const links = EventChannel('com.llfbandit.app_links/events');
  messenger.setMockStreamHandler(links, MockStreamHandler.inline(onListen: (_, _) {}));
  addTearDown(() {
    messenger.setMockStreamHandler(links, null);
    for (final channel in channels) {
      messenger.setMockMethodCallHandler(MethodChannel(channel), null);
    }
    folder.deleteSync(recursive: true);
  });
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
    await tester.pump(const Duration(milliseconds: 120));
  }
  await tester.pump(const Duration(seconds: 1));
}

Future<FakeGateway> _app(WidgetTester tester, {bool waiting = false}) async {
  phone(tester);
  _stubPlugins(tester);
  final gw = (await tester.runAsync(
    () => FakeGateway.start(welcomeLine: _welcome, fleetLine: _fleet(waiting: waiting)),
  ))!;
  gw.channelFor = (_) => [_channel];
  gw.turnsFor = (watch) => waiting && watch.pane == 'w17:p3' ? _asked : null;
  final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
  addTearDown(() async {
    native.dispose();
    await gw.stop();
  });
  await tester.pumpWidget(AgentTerminalApp(
    native: native,
    pairStore: MemoryPairStore(pairing(gw.port)),
    settingsStore: MemorySettingsStore(),
    screenLight: _Light(),
  ));
  for (var i = 0; i < 100 && find.text('nails').evaluate().isEmpty; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
  }
  await _settle(tester);
  // The fake gateway may answer the first connection after it hung up.
  expect(tester.takeException(), anyOf(isNull, isA<SocketException>()));
  return gw;
}

Finder _tile(String pane) => find.byWidgetPredicate((w) => w is StripTile && w.agent.id == pane);

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.tap(target);
  await _settle(tester);
}

/// Home › nails › the agent's peek › its terminal.
Future<void> _toTerminal(WidgetTester tester, String pane) async {
  await _tap(tester, find.text('nails').first);
  await _tap(tester, _tile(pane));
  expect(find.byType(AgentPeek), findsOneWidget);
  await _tap(tester, find.text('Open terminal'));
  expect(find.byType(TerminalScreen), findsOneWidget);
}

Future<void> _holdInSwitcher(WidgetTester tester, String row) async {
  tester.semantics.tap(find.semantics.byLabel(RegExp(r'^Switch pane\.')));
  await _settle(tester);
  await tester.longPress(find.descendant(of: find.byType(PaneSwitcher), matching: find.bySemanticsLabel(RegExp('^$row'))));
  await _settle(tester);
  expect(find.byType(AgentPeek), findsOneWidget);
}

String _shown(WidgetTester tester) => tester.widget<TerminalScreen>(find.byType(TerminalScreen)).paneId;

List<String> _watching(FakeGateway gw) {
  final watching = <String>{};
  for (final msg in gw.received) {
    if (msg is Watch) watching.add(msg.pane);
    if (msg is Unwatch) watching.remove(msg.pane);
  }
  return watching.toList();
}

void main() {
  setUp(() => FlutterLocalNotificationsPlatform.instance = _NoShade());

  testWidgets("the terminal's goal chip leads up to the goal, and Back to its workspace", (tester) async {
    final semantics = tester.ensureSemantics();
    final gw = await _app(tester);
    await _toTerminal(tester, 'w17:p2');
    expect(_watching(gw), ['w17:p2']);

    await _tap(tester, find.text('#23 ›'));
    expect(find.byType(GoalScreen), findsOneWidget);
    expect(find.byType(TerminalScreen, skipOffstage: false), findsNothing);
    expect(_watching(gw), isEmpty, reason: 'the terminal left the stack, so the host stops streaming it');

    await _tap(tester, find.bySemanticsLabel('Back to the workspace'));
    expect(find.byType(WorkspaceScreen), findsOneWidget);
    await _tap(tester, find.bySemanticsLabel('Back to Home'));
    expect(find.byType(WorkspaceScreen), findsNothing);
    semantics.dispose();
  });

  testWidgets("Home's square for a question on an agent's own screen opens its peek", (tester) async {
    final gw = await _app(tester, waiting: true);
    await _tap(tester, find.byKey(const ValueKey('waiting')));
    expect(find.byType(AgentPeek), findsOneWidget);
    expect(find.byType(TerminalScreen), findsNothing);
    await _tap(tester, find.text('Open terminal'));
    expect(_shown(tester), 'w17:p3');
    await tester.binding.handlePopRoute();
    await _settle(tester);
    expect(find.byType(TerminalScreen), findsNothing);
    expect(_watching(gw), isEmpty, reason: 'the system Back releases it too');
  });

  testWidgets('held in the switcher: the current agent stays, another takes the terminal’s place', (tester) async {
    final semantics = tester.ensureSemantics();
    final gw = await _app(tester);
    await _toTerminal(tester, 'w17:p2');

    await _holdInSwitcher(tester, 'codex 01');
    await _tap(tester, find.text('Open terminal'));
    expect(_shown(tester), 'w17:p2');
    expect(find.byType(PaneSwitcher), findsNothing);

    await _holdInSwitcher(tester, 'claude 01');
    await _tap(tester, find.text('Open terminal'));
    expect(_shown(tester), 'w17:p3');
    expect(_watching(gw), ['w17:p3']);
    await tester.binding.handlePopRoute();
    await _settle(tester);
    expect(find.byType(WorkspaceScreen), findsOneWidget);
    expect(find.byType(TerminalScreen, skipOffstage: false), findsNothing);
    semantics.dispose();
  });

  testWidgets('a refused terminate says why in the peek; a done one closes the terminal it was over', (tester) async {
    final semantics = tester.ensureSemantics();
    final gw = await _app(tester);
    gw.terminateFor = (msg) => [jsonEncode({'type': 'terminate_failed', 'request': msg.request, 'reason': 'pane is busy'})];
    await _toTerminal(tester, 'w17:p3');
    await _holdInSwitcher(tester, 'claude 01');

    Future<void> terminate() async {
      final hold = await tester.startGesture(tester.getCenter(find.byType(HoldToTerminate)));
      await tester.pump(const Duration(milliseconds: 1100));
      await hold.up();
      await _settle(tester);
    }

    await terminate();
    expect(find.text("// claude 01 wasn't terminated"), findsOneWidget);
    expect(find.text('pane is busy'), findsOneWidget);

    gw.terminateFor = (msg) => [_fleet(loose: false), jsonEncode({'type': 'terminated', 'request': msg.request, 'pane': msg.pane})];
    await terminate();
    expect(find.byType(AgentPeek), findsNothing);
    expect(find.byType(TerminalScreen, skipOffstage: false), findsNothing);
    expect(find.byType(WorkspaceScreen), findsOneWidget);
    semantics.dispose();
  });
}
