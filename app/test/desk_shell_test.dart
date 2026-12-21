import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show TextField;
import 'package:redil/app.dart';
import 'package:redil/diag/desk_diag.dart';
import 'package:redil/diag/diag_file.dart';
import 'package:redil/native/fake_at_native.dart';
import 'package:redil/pairing/pair_store.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/screens/desktop/desk_keys.dart';
import 'package:redil/screens/desktop/desk_pane.dart';
import 'package:redil/screens/desktop/desk_palette.dart';
import 'package:redil/screens/desktop/desk_rail.dart';
import 'package:redil/screens/desktop/desk_shell.dart';
import 'package:redil/screens/goal_view.dart';
import 'package:redil/screens/home.dart';
import 'package:redil/screens/home_menu.dart';
import 'package:redil/screens/terminal.dart';
import 'package:redil/screens/workspace_menu.dart';
import 'package:redil/screens/workspace_view.dart';
import 'package:redil/state/settings.dart';

import 'support/app_harness.dart';
import 'support/fake_gateway.dart';
import 'support/screen_helpers.dart';

const _welcome = '{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _lead = {'kind': 'agent', 'pane': 'w1:p1', 'profile': 'hermes'};

Map<String, Object?> _goal(String id, String title, {int? askedAt}) => {
      'id': id,
      'title': title,
      'state': askedAt == null ? 'working' : 'blocked',
      'lead': _lead,
      'done': 0,
      'tasks': 0,
      if (askedAt != null)
        'questions': [
          {'task': id, 'by': _lead, 'text': 'Why $title?', 'at': askedAt},
        ],
    };

Map<String, Object?> _workspace(String id, String label, List<Map<String, Object?>> goals) => {
      'id': id,
      'label': label,
      'repo': label,
      'linked_worktree': false,
      'path': '/home/x/workspace/$label',
      'panes': [
        {
          'id': '$id:p1',
          'tab': 1,
          'kind': {'kind': 'agent', 'harness': {'name': 'hermes'}, 'status': 'working', 'completion_seq': 1, 'state_change_seq': 1},
          'title': 'Lead',
          'size': {'cols': 120, 'rows': 40},
          'seen': true,
          'member': {'lead': true},
        },
      ],
      'channel': {'id': label, 'on_hold': 0, 'in_play': goals.length, 'goals': goals},
    };

String _fleet(List<Map<String, Object?>> workspaces) =>
    jsonEncode({'type': 'fleet', 'revision': 3, 'workspaces': workspaces});

final _two = _fleet([
  _workspace('w1', 'nails', [_goal('23', 'Reminder email', askedAt: 1795340200), _goal('24', 'Newsletter')]),
  _workspace('w2', 'shop', [_goal('30', 'Checkout', askedAt: 1795340300)]),
]);

final class _Desk {
  _Desk(this.tester, this.gateway, this.settings);

  final WidgetTester tester;
  final FakeGateway gateway;
  final MemorySettingsStore settings;

  Future<void> settle() async {
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 30)));
      await tester.pump(const Duration(milliseconds: 120));
    }
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> resize(double width, double height) async {
    tester.view.physicalSize = Size(width, height);
    await settle();
  }

  Future<void> tap(Finder finder) async {
    await tester.tap(finder);
    await settle();
  }

  Future<void> key(LogicalKeyboardKey key, {String? character}) async {
    await tester.sendKeyDownEvent(key, character: character);
    await tester.sendKeyUpEvent(key);
    await settle();
  }

  Future<void> control(LogicalKeyboardKey letter) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(letter);
    await tester.sendKeyUpEvent(letter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await settle();
  }

  DeskRail get rail => tester.widget<DeskRail>(find.byType(DeskRail));
  DeskPaneContainer get pane => tester.widget<DeskPaneContainer>(find.byType(DeskPaneContainer));
  String? get canvas {
    final found = find.byType(WorkspaceScreen);
    return found.evaluate().isEmpty ? null : tester.widget<WorkspaceScreen>(found).workspaceId;
  }

  String? get goal {
    final found = find.byType(GoalScreen);
    return found.evaluate().isEmpty ? null : tester.widget<GoalScreen>(found).goalId;
  }

  Iterable<String> get watched => gateway.received.whereType<Watch>().map((msg) => msg.pane);
  Iterable<String> get unwatched => gateway.received.whereType<Unwatch>().map((msg) => msg.pane);
}

Future<_Desk> _start(WidgetTester tester, {Size size = const Size(1440, 900), String? fleet, DeskDiag Function()? diag}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  stubPlugins(tester);
  final gateway = (await tester.runAsync(() => FakeGateway.start(welcomeLine: _welcome, fleetLine: fleet ?? _two)))!;
  final native = FakeAtNative(forwardTarget: ('127.0.0.1', gateway.port));
  addTearDown(() async {
    native.dispose();
    await gateway.stop();
  });
  final settings = MemorySettingsStore();
  final desk = _Desk(tester, gateway, settings);
  await tester.pumpWidget(RedilApp(
    native: native,
    pairStore: MemoryPairStore(pairing(gateway.port)),
    settingsStore: settings,
    screenLight: TestLight(),
    diag: diag?.call(),
  ));
  for (var i = 0; i < 100 && find.text('nails').evaluate().isEmpty && find.text('ni').evaluate().isEmpty; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
    if (fleet != null && i > 20) break;
  }
  await desk.settle();
  // The fake gateway may answer the first connection after it hung up.
  tester.takeException();
  return desk;
}

/// The pairing pane asks for a camera; none answers.
void _noCamera(WidgetTester tester) {
  const name = 'dev.steenbakker.mobile_scanner/scanner';
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(const MethodChannel('$name/method'), (_) async => null);
  for (final events in ['event', 'deviceOrientation']) {
    messenger.setMockStreamHandler(EventChannel('$name/$events'), MockStreamHandler.inline(onListen: (_, _) {}));
  }
}

final class _Lines implements DiagSink {
  final all = <String>[];

  @override
  void add(String line) => all.add(line);

  @override
  Future<void> close() async {}
}

Finder _goalRow(String workspace, String goal) => find.byKey(Key('desk-goal-$workspace-$goal'));

void main() {
  setUp(() => FlutterLocalNotificationsPlatform.instance = NoShade());

  testWidgets('the desk starts at 1024 x 600, its rail full from 1280', (tester) async {
    final desk = await _start(tester, size: const Size(1023, 700));
    expect(find.byType(HomeScreen), findsOneWidget);
    expect(find.byType(DeskShell), findsNothing);

    await desk.resize(1024, 599);
    expect(find.byType(DeskShell), findsNothing);

    await desk.resize(1024, 600);
    expect(find.byType(HomeScreen), findsNothing);
    expect(desk.rail.collapsed, isTrue);
    expect(desk.canvas, 'w1');
    expect(tester.widget<WorkspaceScreen>(find.byType(WorkspaceScreen)).showBack, isFalse);

    await desk.resize(1440, 900);
    expect(desk.rail.collapsed, isFalse);
  });

  testWidgets('a workspace takes the canvas and a goal the pane, which its row closes', (tester) async {
    final desk = await _start(tester);
    await desk.tap(find.byKey(const Key('desk-ws-w2')));
    expect(desk.canvas, 'w2');
    expect((await desk.settings.read()).deskWorkspace, 'w2');

    await desk.tap(_goalRow('w2', '30'));
    expect(desk.goal, '30');
    expect(desk.pane.accentPrefix, 'shop');
    expect(desk.pane.rest, '#30 Checkout');

    await desk.tap(_goalRow('w2', '30'));
    expect(desk.goal, isNull);

    await desk.tap(_goalRow('w2', '30'));
    await desk.tap(find.byKey(const Key('desk-pane-full')));
    expect(desk.pane.focus, isTrue);
    await desk.tap(find.byKey(const Key('desk-ws-w1')));
    expect(desk.pane.focus, isFalse);
    expect(desk.canvas, 'w1');
    expect(desk.goal, '30');
  });

  testWidgets('Escape leaves full width first, then the pane', (tester) async {
    final desk = await _start(tester);
    await desk.tap(_goalRow('w1', '23'));
    await desk.key(LogicalKeyboardKey.keyF, character: 'f');
    expect(desk.pane.focus, isTrue);
    await desk.key(LogicalKeyboardKey.escape);
    expect(desk.pane.focus, isFalse);
    expect(desk.goal, '23');
    await desk.key(LogicalKeyboardKey.escape);
    expect(desk.goal, isNull);
  });

  testWidgets('N walks the questions oldest first', (tester) async {
    final desk = await _start(tester);
    await desk.key(LogicalKeyboardKey.keyN, character: 'n');
    expect(desk.goal, '23');
    await desk.key(LogicalKeyboardKey.keyN, character: 'n');
    expect(desk.goal, '30');
    expect(desk.canvas, 'w2');
  });

  testWidgets('[ and Ctrl B fold the rail, and the choice is kept', (tester) async {
    final desk = await _start(tester);
    await desk.key(LogicalKeyboardKey.bracketLeft, character: '[');
    expect(desk.rail.collapsed, isTrue);
    expect((await desk.settings.read()).deskRail, DeskRailMode.min);
    await desk.control(LogicalKeyboardKey.keyB);
    expect(desk.rail.collapsed, isFalse);
  });

  testWidgets('Ctrl K searches and runs what is chosen; ? lists the keys', (tester) async {
    final desk = await _start(tester);
    await desk.control(LogicalKeyboardKey.keyK);
    expect(find.byType(DeskPalette), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'checkout');
    await desk.settle();
    // A shortcut typed into the search is only a letter.
    await desk.key(LogicalKeyboardKey.keyF, character: 'f');
    await desk.key(LogicalKeyboardKey.enter);
    expect(find.byType(DeskPalette), findsNothing);
    expect(desk.goal, '30');
    expect(desk.pane.byPointer, isFalse);

    await desk.key(LogicalKeyboardKey.slash, character: '?');
    expect(find.byType(DeskKeysDialog), findsOneWidget);
    await desk.key(LogicalKeyboardKey.escape);
    expect(find.byType(DeskKeysDialog), findsNothing);
    expect(desk.goal, '30', reason: 'the sheet took the Escape');
  });

  testWidgets('single letters do nothing while typing, and Ctrl K still searches', (tester) async {
    final desk = await _start(tester);
    await desk.tap(_goalRow('w1', '24'));
    final box = find.descendant(of: find.byType(GoalScreen), matching: find.byType(TextField));
    await desk.tap(box);
    await desk.key(LogicalKeyboardKey.keyN, character: 'n');
    await desk.key(LogicalKeyboardKey.bracketLeft, character: '[');
    expect(desk.goal, '24');
    expect(desk.rail.collapsed, isFalse);
    await desk.control(LogicalKeyboardKey.keyK);
    expect(find.byType(DeskPalette), findsOneWidget);
  });

  testWidgets('J and K move through the rail and Enter opens', (tester) async {
    final desk = await _start(tester);
    // w1, its question, goals 23 and 24, then w2.
    await desk.key(LogicalKeyboardKey.keyJ, character: 'j');
    expect(desk.rail.focusedItemKey, DeskRail.askKey('w1'));
    await desk.key(LogicalKeyboardKey.keyJ, character: 'j');
    await desk.key(LogicalKeyboardKey.arrowDown);
    expect(desk.rail.focusedItemKey, DeskRail.goalKey('w1', '24'));
    await desk.key(LogicalKeyboardKey.enter);
    expect(desk.goal, '24');
    await desk.key(LogicalKeyboardKey.keyK, character: 'k');
    expect(desk.rail.focusedItemKey, DeskRail.goalKey('w1', '23'));
  });

  testWidgets('the terminal in the pane streams until it closes or the desk goes', (tester) async {
    final desk = await _start(tester);
    await desk.key(LogicalKeyboardKey.keyT, character: 't');
    expect(find.byType(TerminalScreen), findsOneWidget);
    expect(desk.pane.rest, 'terminal');
    expect(desk.watched, ['w1:p1']);
    expect(desk.unwatched, isEmpty);

    await desk.tap(find.byKey(const Key('desk-pane-close')));
    expect(find.byType(TerminalScreen), findsNothing);
    expect(desk.unwatched, ['w1:p1']);

    await desk.key(LogicalKeyboardKey.keyT, character: 't');
    await desk.resize(900, 700);
    expect(find.byType(TerminalScreen), findsNothing);
    expect(desk.unwatched, ['w1:p1', 'w1:p1']);

    await desk.resize(1440, 900);
    expect(find.byType(TerminalScreen), findsOneWidget);
    expect(desk.watched, hasLength(3));
  });

  testWidgets('Settings and pairing open in the pane', (tester) async {
    _noCamera(tester);
    final desk = await _start(tester);
    await desk.tap(find.byKey(const Key('desk-settings')));
    expect(desk.pane.rest, 'settings');
    await desk.tap(find.byKey(const Key('desk-session')));
    await desk.tap(find.text('Pair again…'));
    expect(desk.pane.rest, 'pair');
  });

  testWidgets('a right click on a workspace or a goal gives its menu', (tester) async {
    final copied = <String>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied.add((call.arguments as Map<Object?, Object?>)['text']! as String);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    final desk = await _start(tester);

    await tester.tap(find.byKey(const Key('desk-ws-w2')), buttons: kSecondaryButton);
    await desk.settle();
    expect(find.text('Open workspace'), findsOneWidget);
    expect(find.text('Answer the oldest question'), findsOneWidget);
    expect(find.text('Open terminal'), findsOneWidget);
    await desk.tap(find.text('Copy path'));
    expect(copied, ['/home/x/workspace/shop']);

    await tester.tap(_goalRow('w1', '24'), buttons: kSecondaryButton);
    await desk.settle();
    expect(find.text('#24 Newsletter'), findsOneWidget);
    expect(find.text('Answer the oldest question'), findsNothing);
    await desk.tap(find.text('Open full width'));
    expect(desk.goal, '24');
    expect(desk.pane.focus, isTrue);

    await tester.tap(_goalRow('w1', '24'), buttons: kSecondaryButton);
    await desk.settle();
    await desk.tap(find.text('Copy goal number'));
    expect(copied.last, '#24');
  });

  testWidgets("the canvas's settings open without an error", (tester) async {
    final desk = await _start(tester);
    await desk.tap(find.bySemanticsLabel('Channel settings'));
    expect(find.byType(WorkspaceMenu), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('with no workspace the canvas says there is nothing to show', (tester) async {
    await _start(tester, fleet: _fleet(const []));
    expect(find.text('// nothing to show yet'), findsOneWidget);
    expect(find.byType(WorkspaceScreen), findsNothing);
  });

  testWidgets('what the host says unasked is drawn with nothing else happening', (tester) async {
    final lines = _Lines();
    late final DeskDiag diag;
    final desk = await _start(tester, diag: () => diag = DeskDiag(lines, now: tester.binding.clock.now));
    await desk.tap(_goalRow('w1', '23'));
    expect(desk.goal, '23');

    /// Real time for the socket, then single frames: no tap, key or resize.
    Future<void> arrive(String line) async {
      desk.gateway.push(line);
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 20));
      }
    }

    await arrive('{"type":"channel","channel":"nails","from":0,"start":true,"entries":['
        '{"kind":"goal","id":"23","by":{"kind":"you"},"at":1795340000,"text":"Reminder email","state":"working",'
        '"lead":{"kind":"agent","pane":"w1:p1","profile":"hermes"},"tasks":0},'
        '{"kind":"message","id":"40",'
        '"by":{"kind":"agent","pane":"w1:p1","profile":"hermes"},"at":1795341000,'
        '"text":"The mail went out.","thread":"23"}]}');
    expect(find.textContaining('The mail went out.', findRichText: true), findsWidgets);

    await arrive('{"type":"canvas","channel":"nails","canvas":{"notes":'
        '[{"id":"90","by":{"kind":"you"},"at":1795341100,"text":"Waitlist by text"}]}}');
    expect(find.textContaining('Waitlist by text', findRichText: true), findsWidgets);
  
    await desk.key(LogicalKeyboardKey.keyT, character: 't');
    await arrive('{"type":"turns","pane":"w1:p1","from":0,"turns":[{"kind":"agent","text":"Said.","complete":true}]}');
    final log = lines.all.join('\n');
    expect(log, contains('host canvas nails notes=1'));
    expect(log, contains('host turns pane=w1:p1 from=0 n=1'));
    expect(log, isNot(contains('STALL')), reason: 'every frame was pumped');

    // What a stall would report about the terminal in the pane.
    final drawn = diag.terminal!();
    expect((drawn.pane, drawn.view, drawn.turns, drawn.pending), ('w1:p1', 'zen', 1, 0));
    expect(diag.inState!(drawn.pane), (turns: 1, pending: 0));
    await diag.close();
  });

  testWidgets('Ctrl K New workspace opens the form and selects the created workspace', (tester) async {
    final desk = await _start(tester);
    await desk.control(LogicalKeyboardKey.keyK);
    expect(find.byType(DeskPalette), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'new workspace');
    await desk.settle();
    await desk.key(LogicalKeyboardKey.enter);
    expect(find.byType(DeskPalette), findsNothing);
    expect(find.byType(HomeMenu), findsOneWidget);
    expect(find.text('Create workspace'), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, '~/workspace/agent-lab');
    await desk.settle();
    await desk.tap(find.text('Create workspace'));

    final sent = desk.gateway.received.whereType<CreateWorkspaceMsg>().single;
    expect(sent.cwd, '~/workspace/agent-lab');

    desk.gateway.push(_fleet([
      _workspace('w1', 'nails', [_goal('23', 'Reminder email', askedAt: 1795340200), _goal('24', 'Newsletter')]),
      _workspace('w2', 'shop', [_goal('30', 'Checkout', askedAt: 1795340300)]),
      _workspace('w3', 'agent-lab', const []),
    ]));
    desk.gateway.push(jsonEncode({'type': 'workspace_created', 'request': sent.request, 'workspace': 'w3'}));
    await desk.settle();

    expect(find.byType(HomeMenu), findsNothing);
    expect(desk.canvas, 'w3');
    expect((await desk.settings.read()).deskWorkspace, 'w3');
  });
}
