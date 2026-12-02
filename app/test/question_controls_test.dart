import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/agent_peek.dart';
import 'package:agent_terminal/screens/agent_peek_of.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/workspace_goals.dart';
import 'package:agent_terminal/state/settings.dart';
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

/// A Hermes clarify after `Other`: a long question over the reply field.
const _typedAnswer = Question(
  pane: _paneId,
  episode: 0,
  text: 'Before I add anything: the ledger already has an own-funds contribution of 200,00 € in cash on 10/11, '
      'with the generic concept "Aportación de fondos propios". There is also 100 € on 9/11 for the Polymnea '
      "installment. Could that 200 € on 10/11 be the same money as your partner's commissions (cash on ~6/11)? "
      'If it is and I add another 200 €, it gets counted twice: the cash balance would show +192,89 € when it '
      'really has −7,11 €.',
  kind: TextQuestion(),
);

/// Miguel's Android in logical pixels (1263x2576 at dpr 3), keyboard up.
const _phone = Size(421, 858);
const _keyboard = 377.0;

AppState _state(
  Question? question, {
  Harness harness = const CodexHarness(),
  String title = 'Add workspace close slider',
  AgentStatus status = AgentStatus.blocked,
}) =>
    AppState(
      connection: Connection.live,
      host: 'devbox',
      session: 'pi',
      workspaces: [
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
              kind: AgentKind(harness: harness, status: status, completionSeq: 0, stateChangeSeq: 0),
              title: title,
              size: null,
              seen: true,
            ),
          ],
        ),
      ],
      questions: {_paneId: ?question},
    );

Future<List<Answer>> _pumpSheet(WidgetTester tester, Question question, {double keyboard = 0}) async {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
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
        child: AgentPeek(
          agent: peekAgent(
            state,
            state.workspaceOf(_paneId)!,
            workspaceModel(state, state.workspaceOf(_paneId)!.id),
            state.paneById(_paneId)!,
          ),
          onOpenGoal: () {},
          onOpenTerminal: () {},
          onTerminate: () {},
          onAnswer: answers.add,
        ),
      ),
    ),
  ));
  return answers;
}

/// The terminal as the app routes it: lifted above the keyboard (app.dart `_push`).
Future<List<Answer>> _pumpTerminal(
  WidgetTester tester,
  Question? question,
  Harness harness, {
  double keyboard = _keyboard,
  AgentStatus status = AgentStatus.blocked,
  Connection connection = Connection.live,
}) async {
  tester.view.physicalSize = _phone;
  tester.view.devicePixelRatio = 1;
  tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
  addTearDown(tester.view.reset);
  final answers = <Answer>[];
  final state = reduce(
    _state(
      question,
      harness: harness,
      status: status,
      title: '⚠️ Añadir gastos de materiales… · claude-opus-5-5 · …space/nails-development',
    ),
    ConnectionEvent(connection),
  );
  await tester.pumpWidget(MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(fontFamily: AtFonts.sans, useMaterial3: false),
    home: Builder(
      builder: (context) => Material(
        color: AtColors.bg,
        child: Padding(
          padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
          child: TerminalScreen(
            state: state,
            paneId: _paneId,
            native: FakeAtNative(),
            initialView: TerminalView.zen,
            openRaw: (_) async => throw StateError('the zen view never opens a session'),
            onSend: (_) => true,
            onResend: (_) {},
            onDelete: (_) {},
            onAnswer: answers.add,
            onStop: () {},
            onBack: () {},
            onRetry: () {},
            onSwitch: (_) {},
          ),
        ),
      ),
    ),
  ));
  await tester.pump(const Duration(seconds: 1));
  return answers;
}

/// Field and Send whole above the keyboard, the question still in view, and
/// a reply typed there goes out.
Future<void> _expectReplyInReach(WidgetTester tester, List<Answer> answers) async {
  expect(tester.takeException(), isNull);
  final top = tester.view.physicalSize.height - _keyboard;
  final field = find.byType(TextField).last;
  final send = find.widgetWithText(AtButton, 'Send');
  expect(tester.getRect(field).bottom, lessThanOrEqualTo(top));
  expect(tester.getRect(send).bottom, lessThanOrEqualTo(top));
  final question = find.textContaining('Before I add anything');
  expect(tester.getRect(question).top, lessThan(tester.getRect(field).top));
  expect(tester.getRect(question).top, greaterThanOrEqualTo(0));

  await tester.enterText(field, 'these are separate');
  await tester.pump();
  await tester.tap(send);
  expect([for (final answer in answers) answer.toJson()], [const ReplyAnswer('these are separate').toJson()]);
}

/// Six options long enough to wrap: the most a clarify draws.
const _manyOptions = Question(
  pane: _paneId,
  episode: 0,
  text: 'Which of these should I do before the release branch is cut and the store build goes out tonight?',
  kind: ChooseQuestion([
    'Rebuild the debug APK and rerun the whole integration suite on the emulator',
    'Skip the workout session test for now and file it as a known failure',
    'Bump the version code, regenerate the screenshots and update the changelog',
    'Stop here and wait for me to look at the failing test myself',
    'Revert the last two commits on the branch and start again from main',
    'Other (type your answer)',
  ]),
);

const _secret = Question(
  pane: _paneId,
  episode: 0,
  text: 'sudo password required',
  kind: SecretQuestion(need: 'your sudo password', lines: ['🔐 sudo password required']),
);

const _unreadable = Question(
  pane: _paneId,
  episode: 0,
  text: '',
  kind: UnreadableQuestion([' ☐ Fruit', '', ' [ ] Apple', ' [ ] Pear', ' Submit', ' Esc to cancel']),
);

/// The bottom of what the user can see: the screen above the keyboard.
double _visible(WidgetTester tester) => tester.view.physicalSize.height - tester.view.viewInsets.bottom;

/// [control] lies whole on screen, and a tap on it answers [expected].
Future<void> _expectAnswers(WidgetTester tester, List<Answer> answers, Finder control, Answer expected) async {
  expect(tester.takeException(), isNull);
  expect(tester.getRect(control).bottom, lessThanOrEqualTo(_visible(tester)));
  await tester.tap(control);
  await tester.pump();
  expect([for (final answer in answers) answer.toJson()], [expected.toJson()]);
}

void main() {
  group('every ask in the terminal keeps its answers on screen', () {
    testWidgets('a 50-line command to approve', (tester) async {
      final answers = await _pumpTerminal(tester, _longQuestion, const CodexHarness(), keyboard: 0);
      await _expectAnswers(tester, answers, find.text('Allow'), const AllowAnswer());
      expect(tester.getRect(find.textContaining('Would you like to run')).top, greaterThanOrEqualTo(0));
    });

    testWidgets('six wrapped choices', (tester) async {
      final answers = await _pumpTerminal(tester, _manyOptions, const HermesHarness(), keyboard: 0);
      await _expectAnswers(tester, answers, find.text('Other (type your answer)'), const PickAnswer(5));
    });

    testWidgets('a secret typed with the keyboard up', (tester) async {
      final answers = await _pumpTerminal(tester, _secret, const HermesHarness());
      final field = find.byType(TextField).last;
      expect(tester.getRect(field).bottom, lessThanOrEqualTo(_visible(tester)));
      await tester.enterText(field, 'hunter2');
      await tester.pump();
      await _expectAnswers(tester, answers, find.widgetWithText(AtButton, 'Send'), const ReplyAnswer('hunter2'));
    });

    testWidgets('an ask it cannot read shows its tail', (tester) async {
      await _pumpTerminal(tester, _unreadable, const ClaudeHarness(), keyboard: 0);
      expect(tester.takeException(), isNull);
      expect(tester.getRect(find.textContaining('Esc to cancel')).bottom, lessThanOrEqualTo(_visible(tester)));
    });
  });

  testWidgets('the composer keeps its text while the keyboard comes and goes, and lets go once it is away', (tester) async {
    await _pumpTerminal(tester, null, const HermesHarness(), keyboard: 0, status: AgentStatus.idle);
    final composer = find.byType(TextField).last;
    await tester.showKeyboard(composer);
    await tester.enterText(composer, 'half a prompt');
    final editable = tester.state<EditableTextState>(find.byType(EditableText).last);

    for (final keyboard in [_keyboard / 2, _keyboard, _keyboard / 2, 0.0]) {
      tester.view.viewInsets = FakeViewPadding(bottom: keyboard);
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(tester.state<EditableTextState>(find.byType(EditableText).last), same(editable));
      // Put away, the keyboard takes the box's focus with it, so nothing reopens it on its own (goal #3866).
      expect(editable.widget.focusNode.hasFocus, keyboard > 0);
      expect(editable.textEditingValue.text, 'half a prompt');
      expect(tester.getRect(composer).bottom, lessThanOrEqualTo(_visible(tester)));
    }
  });

  testWidgets('a long question with the keyboard up keeps its reply field and Send above the keyboard', (tester) async {
    final answers = await _pumpTerminal(tester, _typedAnswer, const HermesHarness());
    await _expectReplyInReach(tester, answers);
  });

  testWidgets('the agent peek rides on the keyboard with its reply field in reach', (tester) async {
    final answers = await _pumpSheet(tester, _typedAnswer);
    await tester.showKeyboard(find.byType(TextField).last);
    tester.view.viewInsets = const FakeViewPadding(bottom: _keyboard);
    await tester.pumpAndSettle();
    await _expectReplyInReach(tester, answers);
  });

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
    expect(find.text('Run the tests?'), findsOneWidget);
    final scrollable = tester.state<ScrollableState>(
      find.ancestor(of: find.text('Run the tests?'), matching: find.byType(Scrollable)).first,
    );
    expect(scrollable.position.maxScrollExtent, 0);
  });

  testWidgets("an approval's other ways to allow fold behind one button, then answer by their index", (tester) async {
    final answers = await _pumpSheet(
      tester,
      const Question(
        pane: _paneId,
        episode: 0,
        text: 'Run this command?',
        kind: ApproveQuestion('chmod -R 755 ./dist', more: ['Allow this session', 'Always allow']),
      ),
    );
    expect(find.text('Deny'), findsOneWidget);
    expect(find.text('Allow'), findsOneWidget);
    expect(find.text('Allow this session'), findsNothing, reason: 'folded until asked for');

    await tester.tap(find.text('More ways to allow'));
    await tester.pump();
    expect(find.text('More ways to allow'), findsNothing, reason: 'the button gives way to the rows');
    expect(find.text('Allow this session'), findsOneWidget);
    expect(find.text('1'), findsNothing, reason: 'the rows carry no number');

    await tester.tap(find.text('Always allow'));
    await tester.tap(find.text('Allow'));
    expect(answers.map((a) => a.toJson()), [
      {'kind': 'pick', 'value': 1},
      {'kind': 'allow'},
    ]);
  });

  testWidgets('a plain approval has no fold', (tester) async {
    await _pumpSheet(tester, const Question(pane: _paneId, episode: 0, text: 'Run it?', kind: ApproveQuestion('ls')));
    expect(find.text('More ways to allow'), findsNothing);
  });

  // Decision AN: nothing is answered while devbox is away, the fold's button
  // and the rows it gives way to included.
  testWidgets("an approval's other ways to allow wait for devbox like every other answer", (tester) async {
    const question = Question(
      pane: _paneId,
      episode: 0,
      text: 'Run this command?',
      kind: ApproveQuestion('chmod -R 755 ./dist', more: ['Allow this session', 'Always allow']),
    );
    final answers = await _pumpTerminal(tester, question, const HermesHarness(), connection: Connection.offline);
    expect(tester.widget<AtButton>(find.widgetWithText(AtButton, 'More ways to allow')).onPressed, isNull);
    await tester.tap(find.text('More ways to allow'));
    await tester.pump();
    expect(find.text('Always allow'), findsNothing, reason: 'nothing folds open while devbox is away');
    expect(answers, isEmpty);

    await _pumpTerminal(tester, question, const HermesHarness());
    await tester.tap(find.text('More ways to allow'));
    await tester.pump();
    expect(find.text('Always allow'), findsOneWidget);

    // The connection drops with the ways already shown: every one waits too.
    await _pumpTerminal(tester, question, const HermesHarness(), connection: Connection.offline);
    await tester.tap(find.text('Always allow'));
    await tester.tap(find.text('Allow'));
    expect(tester.widget<AtButton>(find.widgetWithText(AtButton, 'Allow')).onPressed, isNull);
    expect(answers, isEmpty);
  });
}
