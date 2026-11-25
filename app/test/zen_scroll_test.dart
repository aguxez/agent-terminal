import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _welcome =
    r'{"type":"welcome","proto":1,"host":"devbox","session":"pi","mirror_argv":["m","{pane}"]}';
const _fleet = r'''{"type":"fleet","revision":1,"workspaces":[{"id":"w1","label":"x","repo":null,"linked_worktree":false,"panes":[
 {"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working","completion_seq":0,"state_change_seq":1},"title":"t","size":{"cols":80,"rows":24},"seen":false},
 {"id":"w1:p2","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"working","completion_seq":0,"state_change_seq":1},"title":"u","size":{"cols":80,"rows":24},"seen":false}]}]}''';

/// Replies of uneven height, so a lazy list can only estimate its length.
List<Turn> _conversation(int count, {String tag = '', int tall = 0}) => [
  for (var i = 0; i < count; i++) ...[
    YouTurn(text: 'ask $tag$i', at: 1, answered: true),
    AgentTurn(
      text: [
        'reply $tag$i',
        for (var l = 0; l < (i * 7) % 11; l++) 'line $l',
      ].join('\n\n'),
      complete: true,
    ),
  ],
];

AppState _state(Map<String, List<Turn>> turns) {
  var state = reduce(
    const AppState(),
    ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))),
  );
  state = reduce(state, ServerEvent(ServerMsg.fromJson(jsonObject(_fleet))));
  state = reduce(state, const ConnectionEvent(Connection.live));
  return state.copyWith(turns: turns);
}

Widget _screen(
  AppState state, {
  String pane = 'w1:p1',
  bool Function(String)? onSend,
  void Function(PendingPrompt)? onResend,
}) => MaterialApp(
  home: Material(
    child: TerminalScreen(
      key: ValueKey(pane),
      state: state,
      paneId: pane,
      native: FakeAtNative(),
      initialView: TerminalView.zen,
      openRaw: (_) async => throw StateError('zen only'),
      onSend: onSend ?? (_) => true,
      onResend: onResend ?? (_) {},
      onAnswer: (_) {},
      onStop: () {},
      onBack: () {},
      onRetry: () {},
      onSwitch: (_) {},
    ),
  ),
);

Future<void> _open(WidgetTester tester, Widget screen) async {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(screen);
  await tester.pumpAndSettle();
}

/// How far from the real end of the conversation the view sits, in pixels.
double _gapToEnd(WidgetTester tester) {
  final position = tester
      .state<ScrollableState>(find.byType(Scrollable).first)
      .position;
  return position.maxScrollExtent - position.pixels;
}

bool _visible(WidgetTester tester, String text) =>
    find.text(text).hitTestable().evaluate().isNotEmpty;

void main() {
  testWidgets('a loaded conversation opens at the latest turn', (tester) async {
    await _open(tester, _screen(_state({'w1:p1': _conversation(60)})));
    expect(_visible(tester, 'reply 59'), isTrue);
    expect(_gapToEnd(tester), 0);
  });

  testWidgets('new below lands on the very last turn', (tester) async {
    final first = _conversation(60);
    await _open(tester, _screen(_state({'w1:p1': first})));
    await tester.fling(find.byType(CustomScrollView), const Offset(0, 3000), 3000);
    await tester.pumpAndSettle();
    expect(_visible(tester, 'reply 59'), isFalse);

    // Much taller than anything laid out so far, so the list underestimates its end.
    final more = [...first, ..._conversation(30, tag: 'new ', tall: 40)];
    await tester.pumpWidget(_screen(_state({'w1:p1': more})));
    await tester.pumpAndSettle();
    expect(find.text('new below ↓'), findsOneWidget);

    // Decision BS: the pill is the channel's too, so it rises on and leaves the same way.
    final rest = tester.getTopLeft(find.text('new below ↓')).dy;
    await tester.tap(find.text('new below ↓'));
    await tester.pump();
    await tester.pump(AtMotion.tExit ~/ 2);
    expect(find.text('new below ↓'), findsOneWidget, reason: 'it leaves the way it came');
    expect(tester.getTopLeft(find.text('new below ↓')).dy, greaterThan(rest));
    await tester.pumpAndSettle();
    expect(_visible(tester, 'reply new 29'), isTrue);
    expect(_gapToEnd(tester), 0);
    expect(find.text('new below ↓'), findsNothing);
  });

  testWidgets('reopening a pane keeps where you were reading', (tester) async {
    final state = _state({
      'w1:p1': _conversation(60),
      'w1:p2': _conversation(5),
    });
    await _open(tester, _screen(state));
    await tester.drag(find.byType(CustomScrollView), const Offset(0, 1500));
    await tester.pumpAndSettle();
    expect(_visible(tester, 'ask 0'), isFalse);
    final shown = [
      for (var i = 0; i < 60; i++)
        if (_visible(tester, 'ask $i')) 'ask $i',
    ];
    expect(shown, isNotEmpty);
    expect(_visible(tester, 'reply 59'), isFalse);

    await tester.pumpWidget(_screen(state, pane: 'w1:p2'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(_screen(state));
    await tester.pumpAndSettle();
    for (final text in shown) {
      expect(
        _visible(tester, text),
        isTrue,
        reason: '$text was on screen before leaving',
      );
    }
  });

  testWidgets('new turns follow when you are at the bottom', (tester) async {
    final first = _conversation(40);
    await _open(tester, _screen(_state({'w1:p1': first})));
    final more = [...first, ..._conversation(3, tag: 'live ')];
    await tester.pumpWidget(_screen(_state({'w1:p1': more})));
    await tester.pumpAndSettle();
    expect(_visible(tester, 'reply live 2'), isTrue);
    expect(find.text('new below ↓'), findsNothing);
  });

  testWidgets('queued messages, notices and compactions show in the chat', (
    tester,
  ) async {
    await _open(
      tester,
      _screen(
        _state({
          'w1:p1': [
            const YouTurn(text: 'old ask', at: 1, answered: true),
            const CompactedTurn(at: 1762880000),
            const NoteTurn(text: 'Background Process Finished: cargo test'),
            const AgentTurn(text: 'working on it', complete: false),
            const YouTurn(
              text: 'then deploy',
              at: null,
              answered: false,
              queued: true,
            ),
          ],
        }),
      ),
    );
    expect(find.text('you · queued'), findsOneWidget);
    expect(find.text('then deploy'), findsOneWidget);
    expect(find.textContaining('// context compacted'), findsOneWidget);
    expect(
      find.text('Background Process Finished: cargo test'),
      findsOneWidget,
    );
  });

  testWidgets('a reply growing in place while you read above shows new below', (
    tester,
  ) async {
    final first = [
      ..._conversation(40),
      const AgentTurn(text: 'still writing', complete: false),
    ];
    await _open(tester, _screen(_state({'w1:p1': first})));
    await tester.fling(find.byType(CustomScrollView), const Offset(0, 3000), 3000);
    await tester.pumpAndSettle();

    final grown = [
      ...first.take(first.length - 1),
      const AgentTurn(text: 'still writing, and now done', complete: true),
    ];
    await tester.pumpWidget(_screen(_state({'w1:p1': grown})));
    await tester.pumpAndSettle();
    expect(find.text('new below ↓'), findsOneWidget);
  });

  testWidgets('the keyboard opening does not stop following', (tester) async {
    final first = _conversation(40);
    await _open(tester, _screen(_state({'w1:p1': first})));
    // Scroll memory lives for the app run, so start from the end on purpose.
    await tester.fling(find.byType(CustomScrollView), const Offset(0, -30000), 5000);
    await tester.pumpAndSettle();
    expect(_gapToEnd(tester), 0);

    // The viewport shrinks as the keyboard opens; the offset stays put.
    tester.view.physicalSize = const Size(412, 520);
    await tester.pumpAndSettle();

    final more = [...first, ..._conversation(2, tag: 'live ')];
    await tester.pumpWidget(_screen(_state({'w1:p1': more})));
    await tester.pumpAndSettle();
    expect(_visible(tester, 'reply live 1'), isTrue);
    expect(_gapToEnd(tester), 0);
    expect(find.text('new below ↓'), findsNothing);
  });

  testWidgets('a prompt in flight shows, and an unconfirmed one resends on tap', (
    tester,
  ) async {
    var state = _state({'w1:p1': _conversation(3)});
    state = promptSent(state, 'w1:p1', 'deploy it', 1762880000);
    await _open(tester, _screen(state));
    expect(find.text('you · sending …'), findsOneWidget);
    expect(_visible(tester, 'deploy it'), isTrue);

    state = reduce(
      state,
      ServerEvent(ServerMsg.fromJson(jsonObject(_welcome))),
    );
    state = reduce(
      state,
      ServerEvent(TurnsMsg(pane: 'w1:p1', from: 0, turns: _conversation(3))),
    );
    final resent = <String>[];
    await tester.pumpWidget(
      _screen(state, onResend: (prompt) => resent.add(prompt.text)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('you · not confirmed · tap to resend'));
    expect(resent, ['deploy it']);
  });

  testWidgets('a prompt that could not be sent stays in the composer', (
    tester,
  ) async {
    await _open(
      tester,
      _screen(_state({'w1:p1': _conversation(3)}), onSend: (_) => false),
    );
    await tester.enterText(find.byType(TextField), 'ship it');
    await tester.pump();
    await tester.tap(find.text('↵'));
    await tester.pumpAndSettle();
    expect(find.text('// not sent: no connection, your text is kept'), findsOneWidget);
    expect(find.text('ship it'), findsOneWidget);
  });
}
