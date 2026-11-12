import 'dart:convert';

import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/slash_list.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:at_native/at_native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _cmd = SlashKind.command;
const _skill = SlashKind.skill;

const _commands = [
  SlashCommand(name: 'new', description: 'Start a new session', kind: _cmd),
  SlashCommand(name: 'retry', description: 'Retry the last message', kind: _cmd),
  SlashCommand(name: 'compress', description: 'Compress conversation context', kind: _cmd),
  SlashCommand(name: 'reasoning', description: 'Manage reasoning effort and display', kind: _cmd),
  SlashCommand(name: 'review', description: 'Spawn an independent subagent to review the work', kind: _cmd),
  SlashCommand(name: 'ketchup', description: 'Catch the user up on what changed in this chat', kind: _skill),
  SlashCommand(name: 'interrogate', description: 'Adversarial multi-model review', kind: _skill),
  SlashCommand(name: 'refine', description: 'Save lessons to memory and skills', kind: _skill),
];

List<String> _names(List<SlashRow> rows) => [for (final r in rows) '${r.group.label}:${r.command.name}'];

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["agent-terminal-host","mirror","{pane}"]}';
const _fleet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"datfit","repo":"datfit","linked_worktree":false,"panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working","completion_seq":0,"state_change_seq":4},"title":"Fix the build","size":{"cols":120,"rows":40},"seen":false}]}]}''';
const _turns =
    r'{"type":"turns","pane":"w1:p1","from":0,"turns":[{"kind":"you","text":"/review the herdr bridge","at":1762880000,"answered":false}]}';

const _working =
    r'{"type":"working","pane":"w1:p1","busy":{"verb":"contemplating…","elapsed":61,"extras":["opus 5.5"]}}';

AppState _state() {
  var state = const AppState();
  for (final line in [_welcome, _fleet, _turns, _working]) {
    state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(line))));
  }
  return reduce(state, const ConnectionEvent(Connection.live));
}

Widget _frame(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Material(color: AtColors.bg, child: child),
    );

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

Widget _terminal({
  required List<String> sent,
  required List<String> used,
  TerminalView view = TerminalView.zen,
  Future<RawSession> Function(Pane)? openRaw,
}) =>
    TerminalScreen(
      state: _state(),
      paneId: 'w1:p1',
      native: FakeAtNative(),
      initialView: view,
      openRaw: openRaw ?? (_) async => throw StateError('the zen view never opens a session'),
      onSend: (text) {
        sent.add(text);
        return true;
      },
      onResend: (_) {},
      onAnswer: (_) {},
      onBack: () {},
      onRetry: () {},
      onSwitch: (_) {},
      onStop: () {},
      commands: _commands,
      recentCommands: const ['review', 'ketchup', 'gone-skill'],
      onCommandUsed: used.add,
    );

Finder get _list => find.byType(SlashList);

void main() {
  group('slashQuery', () {
    test('is the partial name of a lone slash word only', () {
      expect(slashQuery('/'), '');
      expect(slashQuery('/Re'), 're');
      expect(slashQuery('/review '), isNull);
      expect(slashQuery('hello /re'), isNull);
      expect(slashQuery(''), isNull);
    });
  });

  group('slashRows', () {
    test('a bare slash lists recent, then commands, then skills', () {
      final rows = slashRows(query: '', commands: _commands, recent: const ['ketchup', 'review', 'missing']);
      expect(_names(rows), [
        'recent:ketchup', 'recent:review',
        'commands:new', 'commands:retry', 'commands:compress', 'commands:reasoning',
        'skills:interrogate', 'skills:refine',
      ]);
    });

    test('typing filters, commands before skills, prefix matches first', () {
      final rows = slashRows(query: 're', commands: _commands, recent: const ['review']);
      expect(_names(rows), [
        'commands:retry', 'commands:reasoning', 'commands:review', 'commands:compress',
        'skills:refine',
      ]);
    });

    test('never more than 30 rows', () {
      final many = [
        for (var i = 0; i < 80; i++) SlashCommand(name: 'skill-$i', description: '', kind: _skill),
      ];
      expect(slashRows(query: '', commands: many, recent: const []), hasLength(slashRowsMax));
      expect(slashRows(query: 'skill', commands: many, recent: const []), hasLength(slashRowsMax));
    });

    test('nothing matching gives no rows', () {
      expect(slashRows(query: 'zzz', commands: _commands, recent: const []), isEmpty);
    });
  });

  test('a used command moves to the front of its harness and only three are kept', () {
    var settings = const Settings();
    for (final name in ['new', 'review', 'ketchup', 'compress', 'review']) {
      settings = settings.usedCommand('hermes', name);
    }
    expect(settings.recentCommands['hermes'], ['review', 'compress', 'ketchup']);
    final back = Settings.fromJson(jsonDecode(jsonEncode(settings.toJson())) as Map<String, Object?>);
    expect(back.recentCommands, settings.recentCommands);
  });

  testWidgets('a slash opens the list above the message box and typing filters it', (tester) async {
    _phone(tester);
    final sent = <String>[], used = <String>[];
    await tester.pumpWidget(_frame(_terminal(sent: sent, used: used)));
    await tester.pump();
    expect(_list, findsNothing);

    await tester.enterText(find.byType(TextField), '/');
    await tester.pump();
    expect(_list, findsOneWidget);
    expect(find.text('// recent'), findsOneWidget);
    expect(find.text('// commands'), findsOneWidget);
    await tester.drag(_list, const Offset(0, -400));
    await tester.pump();
    expect(find.text('// skills'), findsOneWidget, reason: 'the list scrolls inside itself');
    expect(tester.getBottomLeft(_list).dy, lessThanOrEqualTo(tester.getTopLeft(find.byType(TextField)).dy));

    await tester.enterText(find.byType(TextField), '/zzz');
    await tester.pump();
    expect(_list, findsNothing, reason: 'nothing matches, so there is no list');

    await tester.enterText(find.byType(TextField), '/ret');
    await tester.pump();
    expect(find.bySemanticsLabel(RegExp(r'^/retry,')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp(r'^/review,')), findsNothing);
  });

  testWidgets('while the agent works, the list sits between the working line and the box', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_frame(_terminal(sent: [], used: [])));
    await tester.enterText(find.byType(TextField), '/');
    await tester.pump();
    final line = find.textContaining('contemplating');
    expect(line, findsOneWidget);
    expect(tester.getBottomLeft(line).dy, lessThanOrEqualTo(tester.getTopLeft(_list).dy));
    expect(tester.getBottomLeft(_list).dy, lessThanOrEqualTo(tester.getTopLeft(find.byType(TextField)).dy));
  });

  testWidgets('a tap puts the command in the box and sends nothing', (tester) async {
    _phone(tester);
    final sent = <String>[], used = <String>[];
    await tester.pumpWidget(_frame(_terminal(sent: sent, used: used)));
    await tester.enterText(find.byType(TextField), '/re');
    await tester.pump();
    await tester.tap(find.bySemanticsLabel(RegExp(r'^/review,')));
    await tester.pump();

    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller?.text, '/review ');
    expect(sent, isEmpty);
    expect(_list, findsNothing);
  });

  testWidgets('Enter picks the highlighted row, the next Enter sends it', (tester) async {
    _phone(tester);
    final sent = <String>[], used = <String>[];
    await tester.pumpWidget(_frame(_terminal(sent: sent, used: used)));
    await tester.tap(find.byType(TextField));
    await tester.enterText(find.byType(TextField), '/compress');
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await tester.pump();
    final controller = tester.widget<TextField>(find.byType(TextField)).controller;
    expect(controller?.text, '/compress ');
    expect(sent, isEmpty);

    await tester.testTextInput.receiveAction(TextInputAction.send);
    await tester.pump();
    expect(sent, ['/compress']);
    expect(used, ['compress']);
  });

  testWidgets('arrow keys move the highlight, Tab picks, Escape closes', (tester) async {
    _phone(tester);
    final sent = <String>[], used = <String>[];
    await tester.pumpWidget(_frame(_terminal(sent: sent, used: used)));
    await tester.tap(find.byType(TextField));
    await tester.enterText(find.byType(TextField), '/re');
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final controller = tester.widget<TextField>(find.byType(TextField)).controller;
    expect(controller?.text, '/review ');

    await tester.enterText(find.byType(TextField), '/ke');
    await tester.pump();
    expect(_list, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(_list, findsNothing);
    await tester.enterText(find.byType(TextField), '/k');
    await tester.pump();
    expect(_list, findsOneWidget, reason: 'changing the text opens it again');
  });

  testWidgets('the raw view offers the same list on its input line', (tester) async {
    _phone(tester);
    final sent = <String>[], used = <String>[];
    final native = FakeAtNative();
    final link = native.openLink(LinkOptions(
      addr: '127.0.0.1:7322',
      serverKey: 'k',
      deviceKey: DeviceKey(pkcs8: Uint8List(32), publicKey: 'p'),
      clientId: 'c',
      deviceName: 'Pixel',
    ));
    final session = await link.openSession(argv: const ['mirror'], tag: 'pane:w1:p1', cols: 100, rows: 40);
    await tester.pumpWidget(_frame(_terminal(
      sent: sent,
      used: used,
      view: TerminalView.raw,
      openRaw: (_) async => session,
    )));
    await tester.pump();
    await tester.enterText(find.byType(TextField), '/ret');
    await tester.pump();
    expect(_list, findsOneWidget);
    await tester.testTextInput.receiveAction(TextInputAction.send);
    await tester.pump();
    expect(tester.widget<TextField>(find.byType(TextField)).controller?.text, '/retry ');
    expect((session as FakeRawSession).sent, isEmpty, reason: 'picking sends nothing to the pane');
    await tester.pump(const Duration(milliseconds: 50)); // the fake link reports connected 40 ms in
  });

  testWidgets('terminal slash list', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_frame(_terminal(sent: [], used: [])));
    await tester.enterText(find.byType(TextField), '/re');
    await tester.pumpAndSettle();
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    await expectLater(find.byType(MaterialApp), matchesGoldenFile('../docs/screens/terminal-slash.png'));
  });

  testWidgets('a sent command shows in mono', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_frame(_terminal(sent: [], used: [])));
    await tester.pump();
    final rich = tester.widget<RichText>(find.byWidgetPredicate(
      (w) => w is RichText && w.text.toPlainText() == '/review the herdr bridge',
    ));
    TextSpan? command;
    rich.text.visitChildren((span) {
      if (span is TextSpan && span.text == '/review') command = span;
      return command == null;
    });
    expect(command?.style?.fontFamily, AtFonts.mono);
  });
}
