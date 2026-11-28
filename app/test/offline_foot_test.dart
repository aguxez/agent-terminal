import 'dart:async';

import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:at_native/at_native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

String _fleet(String status) => '{"type":"fleet","revision":3,"workspaces":[{"id":"w1","label":"datfit","repo":"datfit","linked_worktree":false,"panes":['
    '{"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"$status","completion_seq":12,"state_change_seq":40},'
    '"title":"Fix the build","size":{"cols":120,"rows":40},"seen":false}]}]}';

const _turns =
    '{"type":"turns","pane":"w1:p1","from":0,"turns":[{"kind":"you","text":"the sidebar overlaps the board","at":1762880000,"answered":true},'
    '{"kind":"agent","text":"Fixed: the board now starts below the sidebar.","complete":true}]}';

const _asked =
    r'{"type":"asked","pane":"w1:p1","episode":40,"text":"Run this command?","kind":{"kind":"approve","command":"git push origin main"}}';

AppState _live({bool blocked = false}) {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet(blocked ? 'blocked' : 'idle')))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_turns))));
  if (blocked) state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_asked))));
  return reduce(state, const ConnectionEvent(Connection.live));
}

AppState _drop(AppState state, Connection to, {int? next}) =>
    reduce(state, ConnectionEvent(to, nextTry: next == null ? null : Duration(seconds: next)));

Widget _screen(
  AppState state, {
  TerminalView view = TerminalView.zen,
  VoidCallback? onRetry,
  List<Answer>? answers,
}) =>
    MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Material(
        color: AtColors.bg,
        child: TerminalScreen(
          state: state,
          paneId: 'w1:p1',
          native: FakeAtNative(),
          initialView: view,
          openRaw: (_) => Completer<RawSession>().future,
          onSend: (_) => true,
          onResend: (_) {},
          onDelete: (_) {},
          onAnswer: (answer) => answers?.add(answer),
          onStop: () {},
          onBack: () {},
          onRetry: onRetry ?? () {},
          onSwitch: (_) {},
        ),
      ),
    );

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

TextField _field(WidgetTester tester) => tester.widget<TextField>(find.byType(TextField));

AtButton _button(WidgetTester tester, String label) =>
    tester.widget<AtButton>(find.widgetWithText(AtButton, label));

void main() {
  testWidgets('zen keeps the draft, the caret and the keyboard through a drop', (tester) async {
    _phone(tester);
    var retried = 0;
    final live = _live();
    await tester.pumpWidget(_screen(live, onRetry: () => retried++));
    await tester.tap(find.byType(TextField));
    await tester.enterText(find.byType(TextField), 'check the onboarding screens too');
    await tester.pump();

    await tester.pumpWidget(_screen(_drop(live, Connection.reconnecting), onRetry: () => retried++));
    expect(find.text('reconnecting …'), findsOneWidget);
    expect(_field(tester).enabled, isNot(false));
    expect(_field(tester).focusNode!.hasFocus, isTrue);
    expect(_button(tester, '↵').onPressed, isNull);

    await tester.pumpWidget(_screen(_drop(live, Connection.offline, next: 8), onRetry: () => retried++));
    expect(find.text('offline'), findsOneWidget);
    expect(find.text('next try 8s'), findsOneWidget);
    expect(_field(tester).controller!.text, 'check the onboarding screens too');
    expect(_field(tester).focusNode!.hasFocus, isTrue);
    await tester.tap(find.text('Retry'));
    expect(retried, 1);
    expect(_field(tester).focusNode!.hasFocus, isTrue, reason: 'Retry now is a tap beside the box, not a reason to leave it');

    await tester.pumpWidget(_screen(live, onRetry: () => retried++));
    expect(find.text('connected'), findsOneWidget);
    expect(_button(tester, '↵').onPressed, isNotNull);
    await tester.pump(const Duration(milliseconds: 1700));
    expect(find.text('connected'), findsNothing);
    expect(_field(tester).controller!.text, 'check the onboarding screens too');
  });

  testWidgets('the top line keeps the machine name while devbox is away', (tester) async {
    _phone(tester);
    final live = _live();
    for (final to in [Connection.reconnecting, Connection.offline]) {
      await tester.pumpWidget(_screen(_drop(live, to, next: 5)));
      expect(find.text('// devbox [ pi ]'), findsOneWidget);
      expect(find.text('// offline'), findsNothing);
      expect(find.text('// reconnecting …'), findsNothing);
    }
  });

  testWidgets('Retry now keeps its place while an attempt runs, so nothing jumps', (tester) async {
    _phone(tester);
    final live = _live();
    await tester.pumpWidget(_screen(_drop(live, Connection.offline, next: 5)));
    final boxAt = tester.getRect(find.byType(TextField));
    expect(find.bySemanticsLabel('Retry'), findsOneWidget);
    await tester.pumpWidget(_screen(_drop(live, Connection.reconnecting)));
    expect(tester.getRect(find.byType(TextField)), boxAt);
  });

  testWidgets('Enter is orange only while it can send', (tester) async {
    _phone(tester);
    await tester.pumpWidget(_screen(_live()));
    expect(_button(tester, '↵').onPressed, isNull, reason: 'nothing to send in an empty box');
    await tester.enterText(find.byType(TextField), 'go');
    await tester.pump();
    final enter = _button(tester, '↵');
    expect(enter.look, ButtonLook.primary);
    expect(enter.onPressed, isNotNull);
  });

  testWidgets('the raw line stays editable while devbox is away; keys and Enter wait', (tester) async {
    _phone(tester);
    final live = _live();
    await tester.pumpWidget(_screen(live, view: TerminalView.raw));
    expect(_button(tester, '↵').look, ButtonLook.primary);
    expect(_button(tester, '↵').onPressed, isNotNull, reason: 'an empty line still sends Enter');
    await tester.enterText(find.byType(TextField), 'git status');

    await tester.pumpWidget(_screen(_drop(live, Connection.offline, next: 10), view: TerminalView.raw));
    expect(_field(tester).enabled, isNot(false));
    expect(_field(tester).controller!.text, 'git status');
    expect(_button(tester, '↵').onPressed, isNull);
    expect(find.text('Retry'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'git status --short');
    expect(_field(tester).controller!.text, 'git status --short');
  });

  testWidgets('a question stays readable while devbox is away and answers once it is back', (tester) async {
    _phone(tester);
    final answers = <Answer>[];
    final blocked = _live(blocked: true);
    await tester.pumpWidget(_screen(_drop(blocked, Connection.offline, next: 5), answers: answers));
    expect(find.text('Run this command?'), findsOneWidget);
    expect(find.text('offline'), findsOneWidget);
    expect(_button(tester, 'Allow').onPressed, isNull);
    await tester.tap(find.text('Allow'));
    expect(answers, isEmpty);

    await tester.pumpWidget(_screen(blocked, answers: answers));
    await tester.tap(find.text('Allow'));
    expect(answers.single, isA<AllowAnswer>());
  });
}
