import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/agent_sheet.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _paneId = 'w1:p1';

/// A Codex approval for a 50-line heredoc: the question is mostly command.
final _longQuestion = Question(
  pane: _paneId,
  episode: 0,
  text: [
    'Would you like to run the following command?',
    '',
    'Reason: Allow running Flutter tests?',
    '',
    r"$ cat > /tmp/add-close-tests.py <<'PY'",
    for (var i = 1; i <= 50; i++) 'line $i of the script',
    'last line of the script',
  ].join('\n'),
  kind: const ApproveQuestion("cat > /tmp/add-close-tests.py <<'PY'"),
);

AppState _state(Question question) => AppState(
      connection: Connection.live,
      host: 'devbox',
      session: 'pi',
      workspaces: const [
        Workspace(
          id: 'w1',
          label: 'agent-terminal',
          repo: 'agent-terminal',
          linkedWorktree: false,
          path: '/home/aguxez/src/agent-terminal',
          panes: [
            Pane(
              id: _paneId,
              tab: 1,
              kind: AgentKind(harness: CodexHarness(), status: AgentStatus.blocked, completionSeq: 0, stateChangeSeq: 0),
              title: 'Add workspace close slider',
              size: null,
              seen: true,
            ),
          ],
        ),
      ],
      questions: {_paneId: question},
    );

Future<List<Answer>> _pumpSheet(WidgetTester tester, Question question) async {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  final answers = <Answer>[];
  final state = _state(question);
  await tester.pumpWidget(MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
    home: Material(
      color: AtColors.bg,
      child: Align(
        alignment: Alignment.bottomCenter,
        child: AgentSheet(
          state: state,
          pane: state.paneById(_paneId)!,
          onAnswer: answers.add,
          onOpenTerminal: () {},
        ),
      ),
    ),
  ));
  return answers;
}

void main() {
  testWidgets('a question taller than the screen scrolls and keeps its answers in reach', (tester) async {
    final answers = await _pumpSheet(tester, _longQuestion);
    expect(tester.takeException(), isNull);

    final allow = find.text('Allow');
    expect(tester.getRect(allow).bottom, lessThanOrEqualTo(915));
    await tester.tap(allow);
    expect(answers, [const AllowAnswer()]);

    final question = find.textContaining('Would you like to run');
    expect(tester.getRect(question).top, greaterThanOrEqualTo(0));
    final scroll = tester.state<ScrollableState>(find.ancestor(of: question, matching: find.byType(Scrollable)).first).position;
    expect(scroll.maxScrollExtent, greaterThan(0));
    await tester.dragFrom(tester.getTopLeft(question) + const Offset(20, 20), const Offset(0, -3000));
    await tester.pumpAndSettle();
    expect(scroll.pixels, scroll.maxScrollExtent);
    expect(tester.getRect(allow).bottom, lessThanOrEqualTo(915));
  });

  testWidgets('a short question is drawn whole, with nothing to scroll', (tester) async {
    await _pumpSheet(
      tester,
      const Question(pane: _paneId, episode: 0, text: 'Run the tests?', kind: ApproveQuestion(null)),
    );
    final text = tester.widget<Text>(find.text('Run the tests?'));
    expect(text.data, 'Run the tests?');
    final scrollable = tester.state<ScrollableState>(
      find.ancestor(of: find.text('Run the tests?'), matching: find.byType(Scrollable)).first,
    );
    expect(scrollable.position.maxScrollExtent, 0);
  });
}
