import 'dart:convert';

import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/home.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["redil","mirror","{pane}"]}';

const _fleet = r'''{"type":"fleet","revision":3,"workspaces":[
 {"id":"w1","label":"nails","repo":"nails","linked_worktree":false,"path":"/home/aguxez/workspace/nails","panes":[
   {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"codex"},"status":"blocked","completion_seq":2,"state_change_seq":30},"title":"Fix the build","size":null,"seen":true}]}]}''';

const _turns =
    r'{"type":"turns","pane":"w1:p1","from":0,"turns":[{"kind":"you","text":"build it","at":1762880000,"answered":false},{"kind":"agent","text":"Done.","complete":true}]}';

AppState _state() {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_turns))));
  return reduce(state, ConnectionEvent(Connection.live));
}

/// The same pane, with one long message from you.
AppState _longState() {
  var state = reduce(const AppState(), ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))));
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  state = reduce(
    state,
    ServerEvent(ServerMsg.fromJson(jsonObject(jsonEncode({
      'type': 'turns',
      'pane': 'w1:p1',
      'from': 0,
      'turns': [
        {'kind': 'you', 'text': 'a sentence that keeps going ' * 12, 'at': 1762880000, 'answered': false},
      ],
    })))),
  );
  return reduce(state, ConnectionEvent(Connection.live));
}

Widget _terminalTurn(AppState state) => TerminalScreen(
      state: state,
      paneId: 'w1:p1',
      native: FakeAtNative(),
      initialView: TerminalView.zen,
      openRaw: (_) async => throw StateError('the zen view never opens a session'),
      onSend: (_) => true,
      onResend: (_) {},
      onDelete: (_) {},
      onAnswer: (_) {},
      onStop: () {},
      onBack: () {},
      onRetry: () {},
      onSwitch: (_) {},
    );

Widget _frame(Widget child) => MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
      home: Material(color: AtColors.bg, child: child),
    );

Widget _home() => HomeScreen(
      state: _state(),
      settings: const Settings(),
      onOpenAgent: (_) {},
      onOpenWorkspace: (_) {},
      onAgentMenu: (_) {},
      onHomeMenu: () {},
      onSettings: () {},
      onRetry: () {},
      onPairAgain: () {},
    );

Widget _terminal() => TerminalScreen(
      state: _state(),
      paneId: 'w1:p1',
      native: FakeAtNative(),
      initialView: TerminalView.zen,
      openRaw: (_) async => throw StateError('the zen view never opens a session'),
      onSend: (_) => true,
      onResend: (_) {},
      onDelete: (_) {},
      onAnswer: (_) {},
      onStop: () {},
      onBack: () {},
      onRetry: () {},
      onSwitch: (_) {},
    );

Future<void> _window(WidgetTester tester, Size size) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(_frame(_home()));
  await tester.pumpAndSettle();
}

void main() {
  setUp(() => TestWidgetsFlutterBinding.ensureInitialized());

  group('a medium window draws one column (decision BD)', () {
    testWidgets('Home: the phone keeps the window', (tester) async {
      await _window(tester, const Size(412, 915));
      final rows = tester.getRect(find.byType(SingleChildScrollView));
      expect(rows.width, 412);
      expect(rows.left, 0);
    });

    testWidgets('Home: 820 caps the column at 720 and centres it', (tester) async {
      await _window(tester, const Size(820, 1180));
      final rows = tester.getRect(find.byType(SingleChildScrollView));
      expect(rows.width, AtSizes.colMax);
      expect(rows.left, (820 - AtSizes.colMax) / 2);
    });

    testWidgets('Home: the Pad Mini in portrait is a column too', (tester) async {
      await _window(tester, const Size(752, 1203));
      final rows = tester.getRect(find.byType(SingleChildScrollView));
      expect(rows.width, AtSizes.colMax);
      expect(rows.left, (752 - AtSizes.colMax) / 2);
    });

    testWidgets('Home: a phone in landscape is one column too', (tester) async {
      await _window(tester, const Size(1040, 480));
      final rows = tester.getRect(find.byType(SingleChildScrollView));
      expect(rows.width, AtSizes.colMax, reason: 'expanded width, compact height');
      expect(rows.left, (1040 - AtSizes.colMax) / 2);
    });

    testWidgets('Home: an expanded window is not capped', (tester) async {
      await _window(tester, const Size(1203, 752));
      final rows = tester.getRect(find.byType(SingleChildScrollView));
      expect(rows.width, 1203);
      expect(rows.left, 0);
    });
  });

  group('the zen log follows the same column', () {
    testWidgets('the log is the window on a phone', (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_frame(_terminal()));
      await tester.pumpAndSettle();
      expect(tester.getRect(find.byType(CustomScrollView)).width, 412);
    });

    testWidgets('the log is 720 wide and centred at 820', (tester) async {
      tester.view.physicalSize = const Size(820, 1180);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_frame(_terminal()));
      await tester.pumpAndSettle();
      final log = tester.getRect(find.byType(CustomScrollView));
      expect(log.width, AtSizes.colMax);
      expect(log.left, (820 - AtSizes.colMax) / 2);
    });
  });

  group('your message ends where its text ends (decision BD)', () {
    Finder block(String text) => find.ancestor(
          of: find.text(text),
          matching: find.byWidgetPredicate(
            (w) => w is Container && (w.decoration as BoxDecoration?)?.color == AtColors.ink,
          ),
        );

    testWidgets('a one-line reply hugs its text against the column edge', (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_frame(_terminalTurn(_state())));
      await tester.pumpAndSettle();
      final rect = tester.getRect(block('build it'));
      expect(rect.width, lessThan(200), reason: 'no full-width stripe');
      expect(rect.right, closeTo(412 - AtSpace.edgeSheet, 1), reason: 'it sits on the log\'s edge');
    });

    testWidgets('a long reply stops at 480 on an expanded window', (tester) async {
      tester.view.physicalSize = const Size(1203, 752);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_frame(_terminalTurn(_longState())));
      await tester.pumpAndSettle();
      final rect = tester.getRect(block('a sentence that keeps going ' * 12));
      expect(rect.width, AtSizes.msgYouMax);
      // The pane switcher is out beside the log and has taken its 480.
      final log = tester.getRect(find.byType(CustomScrollView));
      expect(log.width, 1203 - AtSizes.paneW);
      expect(rect.right, closeTo(log.right - AtSpace.edgeSheet, 1));
    });

    testWidgets('and at 78% of a phone\'s log', (tester) async {
      tester.view.physicalSize = const Size(412, 915);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_frame(_terminalTurn(_longState())));
      await tester.pumpAndSettle();
      final log = tester.getRect(find.byType(CustomScrollView));
      final rect = tester.getRect(block('a sentence that keeps going ' * 12));
      expect(rect.width, closeTo((log.width - 2 * AtSpace.edgeSheet - 56) * 0.78, 1));
    });
  });
}
