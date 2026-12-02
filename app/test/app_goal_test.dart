import 'dart:convert';
import 'dart:io';

import 'package:agent_terminal/app.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/pairing/pair_store.dart';
import 'package:agent_terminal/notify/actions.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/agent_peek.dart';
import 'package:agent_terminal/screens/canvas/canvas_surface.dart';
import 'package:agent_terminal/screens/canvas/dock_panel.dart';
import 'package:agent_terminal/screen_awake.dart';
import 'package:agent_terminal/screens/goal_view.dart';
import 'package:agent_terminal/screens/question_block.dart';
import 'package:agent_terminal/screens/workspace_menu.dart';
import 'package:agent_terminal/screens/workspace_view.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_gateway.dart';
import 'support/notifications.dart';
import 'support/screen_helpers.dart';

const _welcome = '{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _lead = {'kind': 'agent', 'pane': 'w17:p1', 'profile': 'hermes'};

final _question = {'task': '23', 'by': _lead, 'text': 'Which hour should the reminder go out?', 'at': 1795340200};

final _fleet = jsonEncode({
  'type': 'fleet',
  'revision': 3,
  'workspaces': [
    {
      'id': 'w17',
      'label': 'nails',
      'repo': 'nails',
      'linked_worktree': false,
      'path': '/home/aguxez/workspace/nails',
      'panes': [
        {
          'id': 'w17:p1',
          'tab': 1,
          'kind': {'kind': 'agent', 'harness': {'name': 'hermes'}, 'status': 'working', 'completion_seq': 1, 'state_change_seq': 1},
          'title': 'Lead',
          'size': {'cols': 120, 'rows': 40},
          'seen': false,
          'member': {'lead': true},
        },
      ],
      'channel': {
        'id': 'nails',
        'on_hold': 1,
        'in_play': 1,
        'goals': [
          {'id': '23', 'title': 'Reminder email', 'state': 'blocked', 'lead': _lead, 'done': 0, 'tasks': 0, 'questions': [_question]},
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
    {
      'kind': 'goal',
      'id': '23',
      'by': {'kind': 'you'},
      'at': 1795340120,
      'text': 'Reminder email',
      'state': 'blocked',
      'tasks': 0,
      'lead': _lead,
      'hold': {'by': _lead, 'text': 'Which hour should the reminder go out?', 'at': 1795340200},
    },
  ],
});

final class _Light implements ScreenLight {
  @override
  Future<void> keepOn({required bool on}) async {}
}

final class _NoShade extends FlutterLocalNotificationsPlatform {}

void _stubPlugins(WidgetTester tester) {
  final messenger = tester.binding.defaultBinaryMessenger;
  final folder = Directory.systemTemp.createTempSync('app-goal-');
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

void main() {
  setUp(() => FlutterLocalNotificationsPlatform.instance = _NoShade());

  testWidgets("Home's yellow square opens the goal on its question, and Back leads to its workspace", (tester) async {
    phone(tester);
    _stubPlugins(tester);

    final gw = await tester.runAsync(() => FakeGateway.start(welcomeLine: _welcome, fleetLine: _fleet));
    gw!.channelFor = (_) => [_channel];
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

    Future<void> settle() async {
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
        await tester.pump(const Duration(milliseconds: 120));
      }
      await tester.pump(const Duration(seconds: 1));
    }

    final square = find.bySemanticsLabel('1 question waits for you. Answer the oldest');
    for (var i = 0; i < 100 && square.evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    await settle();
    // The fake gateway may answer the first connection after it hung up.
    expect(tester.takeException(), anyOf(isNull, isA<SocketException>()));
    await tester.tap(square);
    await settle();
    expect(find.byType(GoalScreen), findsOneWidget);
    expect(find.byType(QuestionBlock), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('Back to the workspace'));
    await settle();
    expect(find.byType(GoalScreen), findsNothing);
    expect(find.byType(WorkspaceScreen), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('Back to Home'));
    await settle();
    expect(find.byType(WorkspaceScreen), findsNothing);
    expect(square, findsOneWidget);
  });

  testWidgets('on an expanded window the goal docks beside the canvas, and Back closes it first', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    _stubPlugins(tester);

    final gw = await tester.runAsync(() => FakeGateway.start(welcomeLine: _welcome, fleetLine: _fleet));
    gw!.channelFor = (_) => [_channel];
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
    Future<void> settle() async {
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
        await tester.pump(const Duration(milliseconds: 120));
      }
      await tester.pump(const Duration(seconds: 1));
    }

    final square = find.bySemanticsLabel('1 question waits for you. Answer the oldest');
    for (var i = 0; i < 100 && square.evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    await settle();
    expect(tester.takeException(), anyOf(isNull, isA<SocketException>()));

    await tester.tap(square);
    await settle();
    final canvas = find.byType(WorkspaceScreen);
    final goal = find.byType(GoalScreen);
    expect(find.byType(QuestionBlock), findsOneWidget);
    expect(tester.getRect(goal), const Rect.fromLTRB(800, 0, 1280, 800));
    expect(tester.getRect(canvas), const Rect.fromLTRB(0, 0, 800, 800));
    final surface = tester.state(find.byType(CanvasSurface));
    expect(tester.getRect(find.byType(CanvasSurface)).width, 800);

    await tester.tap(find.descendant(of: canvas, matching: find.bySemanticsLabel('Channel settings')));
    await settle();
    expect(tester.getRect(find.byType(WorkspaceMenu)).right, lessThanOrEqualTo(800));
    await tester.binding.handlePopRoute();
    await settle();
    expect(find.byType(WorkspaceMenu), findsNothing);
    expect(goal, findsOneWidget);

    await tester.tap(find.descendant(of: canvas, matching: find.bySemanticsLabel(RegExp('Go through them, questions first'))));
    await settle();
    expect(find.byType(DockGrab), findsOneWidget);
    await tester.binding.handlePopRoute();
    await settle();
    expect(find.byType(DockGrab), findsNothing);
    expect(goal, findsOneWidget, reason: 'Back closes the dock over the canvas before the pane beside it');

    // Too small to dock: the goal takes the whole window and stays the same screen.
    final held = tester.state(goal);
    tester.view.physicalSize = const Size(412, 915);
    await settle();
    expect(tester.getRect(goal), const Rect.fromLTRB(0, 0, 412, 915));
    expect(tester.state(goal), same(held));
    tester.view.physicalSize = const Size(1280, 800);
    await settle();
    expect(tester.getRect(goal).left, 800);

    await tester.binding.handlePopRoute();
    await settle();
    expect(goal, findsNothing);
    expect(tester.getRect(canvas).width, 1280);
    expect(tester.state(find.byType(CanvasSurface)), same(surface), reason: 'the canvas stays live beside the goal');

    await tester.tap(find.bySemanticsLabel(RegExp('^goal 23,')));
    await settle();
    await tester.flingFrom(const Offset(900, 300), const Offset(300, 0), 1500);
    await settle();
    expect(goal, findsNothing, reason: 'a swipe right carries the pane out');
    expect(canvas, findsOneWidget);

    await tester.binding.handlePopRoute();
    await settle();
    expect(canvas, findsNothing);
  });

  testWidgets('a tap on a held task\'s note opens its goal with that question docked, not the oldest', (tester) async {
    phone(tester);
    _stubPlugins(tester);
    final older = {'task': '23', 'by': _lead, 'text': 'Which hour should the reminder go out?', 'at': 1795340200};
    final newer = {'task': '25', 'by': _lead, 'text': 'Send it from which address?', 'at': 1795340300};
    final fleet = jsonDecode(_fleet) as Map<String, Object?>;
    final channelOf = ((fleet['workspaces']! as List<Object?>).single! as Map<String, Object?>)['channel']! as Map<String, Object?>;
    ((channelOf['goals']! as List<Object?>).single! as Map<String, Object?>)['questions'] = [older, newer];
    final log = jsonDecode(_channel) as Map<String, Object?>;
    (log['entries']! as List<Object?>).add({
      'kind': 'task',
      'id': '25',
      'goal': '23',
      'by': _lead,
      'at': 1795340210,
      'title': 'Pick the sender',
      'state': 'blocked',
      'hold': {'by': _lead, 'text': 'Send it from which address?', 'at': 1795340300},
    });

    final gw = await tester.runAsync(() => FakeGateway.start(welcomeLine: _welcome, fleetLine: jsonEncode(fleet)));
    gw!.channelFor = (_) => [jsonEncode(log)];
    final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
    addTearDown(() async {
      native.dispose();
      await gw.stop();
    });
    final shade = FakePoster();
    await tester.pumpWidget(AgentTerminalApp(
      native: native,
      pairStore: MemoryPairStore(pairing(gw.port)),
      settingsStore: MemorySettingsStore(),
      screenLight: _Light(),
      poster: shade,
    ));
    final square = find.bySemanticsLabel('2 questions wait for you. Answer the oldest');
    for (var i = 0; i < 100 && square.evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    expect(tester.takeException(), anyOf(isNull, isA<SocketException>()));

    shade.tap(const NotifyPayload(pane: 'nails#25', kind: NotifyKind.holds, title: 'hermes needs you', channel: 'nails', task: '25'));
    for (var i = 0; i < 10; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump(const Duration(milliseconds: 120));
    }
    await tester.pump(const Duration(seconds: 1));

    expect(find.byType(GoalScreen), findsOneWidget);
    expect(find.textContaining('1 of 2 · ', findRichText: true), findsOneWidget);
    expect(find.textContaining('#25 Pick the sender', findRichText: true), findsWidgets);
    expect(find.descendant(of: find.byType(QuestionBlock), matching: find.textContaining('#25', findRichText: true)), findsOneWidget);
  });

  /// claude 01 holds #45, a task of no goal.
  String looseFleet() {
    final fleet = jsonDecode(_fleet) as Map<String, Object?>;
    final workspace = (fleet['workspaces']! as List<Object?>).single! as Map<String, Object?>;
    (workspace['channel']! as Map<String, Object?>)['goals'] = <Object?>[];
    (workspace['panes']! as List<Object?>).add({
      'id': 'w17:p2',
      'tab': 2,
      'kind': {'kind': 'agent', 'harness': {'name': 'claude'}, 'status': 'blocked', 'completion_seq': 1, 'state_change_seq': 2},
      'title': 'Backups',
      'size': {'cols': 120, 'rows': 40},
      'seen': false,
      'member': {'hold': '45'},
    });
    return jsonEncode(fleet);
  }

  final looseLog = jsonEncode({
    'type': 'channel',
    'channel': 'nails',
    'from': 0,
    'start': true,
    'entries': [
      {
        'kind': 'task',
        'id': '45',
        'by': {'kind': 'you'},
        'at': 1795340210,
        'title': 'Rotate the backups',
        'state': 'blocked',
        'holder': {'kind': 'agent', 'pane': 'w17:p2', 'profile': 'claude'},
        'hold': {'by': {'kind': 'agent', 'pane': 'w17:p2', 'profile': 'claude'}, 'text': 'Keep seven days or thirty?', 'at': 1795340300},
      },
    ],
  });

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump(const Duration(milliseconds: 120));
    }
    await tester.pump(const Duration(seconds: 1));
  }

  Future<(FakeGateway, FakePoster)> loose(WidgetTester tester) async {
    phone(tester);
    _stubPlugins(tester);
    final gw = (await tester.runAsync(() => FakeGateway.start(welcomeLine: _welcome, fleetLine: looseFleet())))!;
    gw.channelFor = (_) => [looseLog];
    final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
    addTearDown(() async {
      native.dispose();
      await gw.stop();
    });
    final shade = FakePoster();
    await tester.pumpWidget(AgentTerminalApp(
      native: native,
      pairStore: MemoryPairStore(pairing(gw.port)),
      settingsStore: MemorySettingsStore(),
      screenLight: _Light(),
      poster: shade,
    ));
    final square = find.bySemanticsLabel('1 question waits for you. Answer the oldest');
    for (var i = 0; i < 100 && square.evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }
    await settle(tester);
    expect(tester.takeException(), anyOf(isNull, isA<SocketException>()));
    return (gw, shade);
  }

  final asked = find.descendant(of: find.byType(QuestionBlock), matching: find.textContaining('Keep seven days', findRichText: true));

  testWidgets("Home's square on a hold of no goal opens its holder's peek, and Resume lifts it", (tester) async {
    final (gw, _) = await loose(tester);
    await tester.tap(find.bySemanticsLabel('1 question waits for you. Answer the oldest'));
    await settle(tester);
    expect(find.byType(AgentPeek), findsOneWidget);
    expect(find.byType(GoalScreen), findsNothing);
    expect(asked, findsOneWidget);

    await tester.tap(find.text('Resume'));
    await settle(tester);
    final sent = gw.received.whereType<ResumeMsg>().single;
    expect((sent.channel, sent.task), ('nails', '45'));
    expect(find.text('Resume'), findsNothing, reason: 'it reads answered at once');
  });

  testWidgets("a hold's note opens the peek; a refused reply into the task opens the hold again, to resend", (tester) async {
    final (gw, shade) = await loose(tester);
    gw.postFor = (post) => ['{"type":"post_failed","request":${post.request},"reason":"the board did not answer"}'];
    shade.tap(const NotifyPayload(pane: 'nails#45', kind: NotifyKind.holds, title: 'claude needs you', channel: 'nails', task: '45'));
    await settle(tester);
    expect(find.byType(AgentPeek), findsOneWidget);
    expect(asked, findsOneWidget);

    await tester.tap(find.text('Reply'));
    await settle(tester);
    await tester.enterText(find.byType(EditableText).last, 'Thirty.');
    await tester.pump();
    await tester.tap(find.text('Send'));
    await settle(tester);
    final sent = gw.received.whereType<PostMsg>().single;
    expect((sent.channel, sent.thread, sent.text, sent.resume), ('nails', '45', 'Thirty.', true));
    expect(asked, findsOneWidget, reason: 'the hold is open again');
    expect(find.text('you · not sent · the board did not answer · tap to resend'), findsOneWidget);
  });
}
