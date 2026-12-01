import 'dart:convert';
import 'dart:io';

import 'package:agent_terminal/app.dart';
import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/pairing/pair_store.dart';
import 'package:agent_terminal/screen_awake.dart';
import 'package:agent_terminal/screens/agent_menu.dart';
import 'package:agent_terminal/screens/agent_sheet.dart';
import 'package:agent_terminal/screens/channel.dart';
import 'package:agent_terminal/screens/goal_menu.dart';
import 'package:agent_terminal/screens/home_menu.dart';
import 'package:agent_terminal/screens/media_sheet.dart';
import 'package:agent_terminal/screens/sessions_sheet.dart';
import 'package:agent_terminal/screens/settings.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/screens/workspace_drawer.dart';
import 'package:agent_terminal/screens/workspace_menu.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_gateway.dart';
import 'support/screen_helpers.dart';

const _welcome = '{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"],'
    '"launchers":[{"kind":"hermes","args":["--tui"]},{"kind":"claude","args":[]},{"kind":"codex","args":[]}]}';

const _fleet = '{"type":"fleet","revision":3,"workspaces":[{"id":"w17","label":"nails","repo":"nails",'
    '"linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":['
    '{"id":"w17:p38","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working",'
    '"completion_seq":1,"state_change_seq":1},"title":"Lead","size":{"cols":120,"rows":40},"seen":true,'
    '"member":{"lead":true}},'
    '{"id":"w17:p39","tab":2,"kind":{"kind":"agent","harness":{"name":"claude"},"status":"blocked",'
    '"completion_seq":1,"state_change_seq":2},"title":"Fix the build","size":{"cols":120,"rows":40},"seen":false}'
    '],"channel":{"id":"nails","on_hold":0,"in_play":1}}]}';

final _channel = jsonEncode({
  'type': 'channel',
  'channel': 'nails',
  'from': 0,
  'entries': [
    {
      'kind': 'goal',
      'id': '23',
      'by': {'kind': 'you'},
      'at': 1795340120,
      'text': 'Reminder email before each booking\nAdd a reminder email 24 hours before each booking starts.',
      'state': 'working',
      'tasks': 4,
      'lead': {'kind': 'agent', 'pane': 'w17:p38', 'profile': 'hermes'},
    },
    for (var n = 1; n <= 6; n++)
      {
        'kind': 'message',
        'id': '$n',
        'by': {'kind': 'agent', 'pane': 'w17:p38', 'profile': 'hermes'},
        'at': 1795340000 + n * 60,
        'text': 'Update $n from the lead.',
      },
  ],
});

const _sessions = '{"type":"sessions","sessions":[{"name":"pi","workspaces":1,"agents":2,"blocked":1}]}';

const _turns = '{"type":"turns","pane":"w17:p39","from":0,"turns":['
    '{"kind":"you","text":"build it","at":1762880000,"answered":false},'
    '{"kind":"agent","text":"Done.","complete":true}]}';

final class _Light implements ScreenLight {
  @override
  Future<void> keepOn({required bool on}) async {}
}

final class _NoShade extends FlutterLocalNotificationsPlatform {}

void _stubPlugins(WidgetTester tester) {
  final messenger = tester.binding.defaultBinaryMessenger;
  final folder = Directory.systemTemp.createTempSync('build-sweep-');
  const channels = ['com.llfbandit.app_links/messages', 'plugins.flutter.io/path_provider'];
  for (final channel in channels) {
    messenger.setMockMethodCallHandler(MethodChannel(channel), (_) async => folder.path);
  }
  messenger.setMockMethodCallHandler(const MethodChannel('com.fluttercandies/photo_manager'), (_) async => 0);
  final links = EventChannel('com.llfbandit.app_links/events');
  messenger.setMockStreamHandler(links, MockStreamHandler.inline(onListen: (_, _) {}));
  addTearDown(() {
    messenger.setMockStreamHandler(links, null);
    for (final channel in channels) {
      messenger.setMockMethodCallHandler(MethodChannel(channel), null);
    }
    folder.deleteSync(recursive: true);
  });
}

/// What went wrong during [step], by name, so a sweep names the screen that threw.
final class _Sweep {
  _Sweep(this.tester);

  final WidgetTester tester;
  final failures = <String>[];

  Future<void> settle() async {
    for (var i = 0; i < 6; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump(const Duration(milliseconds: 120));
    }
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> step(String name, Future<void> Function() body) async {
    try {
      await body();
      await settle();
    } on Object catch (error) {
      failures.add('$name: threw $error');
    }
    var thrown = tester.takeException();
    while (thrown != null) {
      failures.add('$name: $thrown');
      thrown = tester.takeException();
    }
  }

  /// [T] is on screen: a step that opened nothing is a failure, not a pass.
  void shows<T extends Widget>() => expect(find.byType(T), findsWidgets, reason: 'a $T is open');

  /// Closes the sheet or screen on top.
  Future<void> popOne() async {
    final navigator = tester.state<NavigatorState>(find.byType(Navigator).first);
    if (navigator.canPop()) navigator.pop();
    await settle();
  }

  /// Goes back to Home, whatever is open.
  Future<void> back() async {
    final navigator = tester.state<NavigatorState>(find.byType(Navigator).first);
    while (navigator.canPop()) {
      navigator.pop();
      await settle();
    }
  }
}

Future<void> _sweep(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  _stubPlugins(tester);

  final gw = await tester.runAsync(() => FakeGateway.start(welcomeLine: _welcome, fleetLine: _fleet));
  gw!.channelFor = (_) => [_channel];
  gw.turnsFor = (_) => _turns;
  gw.sessionsLine = _sessions;
  final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
  addTearDown(() async {
    native.dispose();
    await gw.stop();
  });
  await tester.pumpWidget(
    AgentTerminalApp(
      native: native,
      pairStore: MemoryPairStore(pairing(gw.port)),
      settingsStore: MemorySettingsStore(),
      screenLight: _Light(),
    ),
  );
  final sweep = _Sweep(tester);
  for (var i = 0; i < 100 && find.text('nails').evaluate().isEmpty; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
  }
  expect(find.text('nails'), findsWidgets, reason: 'Home lists the workspace');
  await sweep.settle();
  tester.takeException();

  await sweep.step('settings', () async {
    final rail = find.byWidgetPredicate((w) => w is SizedBox && w.width == 44 && w.height == 44);
    await tester.tap(rail.last);
    await sweep.settle();
    sweep.shows<SettingsScreen>();
  });
  await sweep.step('back from settings', () async {
    await tester.binding.handlePopRoute();
    await sweep.settle();
    expect(find.byType(SettingsScreen), findsNothing);
  });

  await sweep.step('sessions sheet', () async {
    await tester.tap(find.textContaining('[ pi ]'));
    await sweep.settle();
    sweep.shows<SessionsSheet>();
  });
  await sweep.back();

  await sweep.step('workspace drawer', () async {
    await tester.tap(find.text('nails').first);
    await sweep.settle();
    sweep.shows<WorkspaceDrawer>();
  });
  await sweep.back();

  await sweep.step('home menu', () async {
    await tester.longPressAt(Offset(size.width / 2, size.height - 40));
    await sweep.settle();
    sweep.shows<HomeMenu>();
  });
  await sweep.back();

  await sweep.step('workspace menu', () async {
    await tester.longPress(find.text('nails').first);
    await sweep.settle();
    sweep.shows<WorkspaceMenu>();
  });

  await sweep.step('channel', () async {
    await tester.tap(find.text('Channel'));
    await sweep.settle();
    sweep.shows<ChannelScreen>();
  });
  await sweep.step('channel: settings sheet', () async {
    await tester.tap(find.bySemanticsLabel('Channel settings'));
    await sweep.settle();
    sweep.shows<WorkspaceMenu>();
  });
  await sweep.popOne();
  await sweep.step('channel: goal menu', () async {
    await tester.longPress(find.textContaining('#23', findRichText: true));
    await sweep.settle();
    sweep.shows<GoalMenu>();
  });
  await sweep.popOne();
  await sweep.step('channel: media sheet', () async {
    await tester.dragFrom(tester.getCenter(find.byType(EditableText)), const Offset(-80, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.byWidgetPredicate((w) => w is Glyph && w.shape == GlyphShape.plus).last);
    await sweep.settle();
    await tester.tap(find.bySemanticsLabel('Media'));
    await sweep.settle();
    sweep.shows<MediaSheet>();
  });
  await sweep.back();

  await sweep.step('agent sheet', () async {
    await tester.tap(find.bySemanticsLabel(RegExp('hermes 01')).first);
    await sweep.settle();
    sweep.shows<AgentSheet>();
  });
  await sweep.step('terminal', () async {
    await tester.tap(find.bySemanticsLabel('Open terminal'));
    await sweep.settle();
    sweep.shows<TerminalScreen>();
  });
  await sweep.back();
  await sweep.step('agent menu', () async {
    await tester.longPress(find.bySemanticsLabel(RegExp('^claude 01')).first);
    await sweep.settle();
    sweep.shows<AgentMenu>();
  });
  await sweep.back();

  expect(sweep.failures, isEmpty);
}

void main() {
  setUp(() => FlutterLocalNotificationsPlatform.instance = _NoShade());

  testWidgets('every screen and sheet opens without a build-phase error, at phone size', (tester) async {
    await _sweep(tester, const Size(412, 915));
  });

  testWidgets('every screen and sheet opens without a build-phase error, at desktop size', (tester) async {
    await _sweep(tester, const Size(1440, 900));
  });
}
