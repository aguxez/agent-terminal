import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/question_block.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/frame.dart';
import 'support/screen_helpers.dart';

const _task = (id: '6', title: 'Run the migration on staging');

Question _question(QuestionKind kind, {String text = 'Can I apply the two pending migrations?', int episode = 0}) =>
    Question(pane: 'w1:p1', episode: episode, text: text, kind: kind);

Future<List<Answer>> _pump(
  WidgetTester tester,
  BlockAsk ask, {
  int waiting = 1,
  bool live = true,
  bool typeSecret = false,
  Widget? trailing,
  List<Answer>? into,
}) async {
  phone(tester);
  final answers = into ?? <Answer>[];
  await tester.pumpWidget(frame(Align(
    alignment: Alignment.bottomCenter,
    child: QuestionBlock(
      agent: 'codex-2',
      task: _task,
      ask: ask,
      waiting: waiting,
      live: live,
      typeSecret: typeSecret,
      trailing: trailing,
      onAnswer: answers.add,
    ),
  )));
  return answers;
}

void main() {
  test('the header counts only while more than one waits', () {
    expect(askHeader(agent: 'codex-2', task: _task), 'codex-2 asks · #6 Run the migration on staging');
    expect(askHeader(agent: 'codex-2', task: _task, waiting: 2), '1 of 2 · codex-2 asks · #6 Run the migration on staging');
    expect(askHeader(agent: 'codex-2'), 'codex-2 asks');
  });

  testWidgets('a board hold shows its question and command, and answers Allow or Deny', (tester) async {
    final answers = await _pump(
      tester,
      const HoldAsk('Can I apply the two pending migrations on staging?', code: 'pnpm prisma migrate deploy'),
      waiting: 2,
    );
    expect(find.text('1 of 2 · codex-2 asks · #6 Run the migration on staging'), findsOneWidget);
    expect(find.text('Can I apply the two pending migrations on staging?'), findsOneWidget);
    expect(find.text('pnpm prisma migrate deploy'), findsOneWidget);
    expect(find.text('More ways to allow'), findsNothing);
    await tester.tap(find.text('Deny'));
    await tester.tap(find.text('Allow'));
    expect(answers, [isA<DenyAnswer>(), isA<AllowAnswer>()]);
  });

  testWidgets('a hold with other ways to allow answers with the one picked', (tester) async {
    final answers = await _pump(tester, const HoldAsk('Force-push?', more: ['Allow for this goal']));
    await tester.tap(find.text('More ways to allow'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Allow for this goal'));
    expect((answers.single as PickAnswer).index, 0);
  });

  testWidgets('a choice sends on tap', (tester) async {
    final answers = await _pump(tester, PaneAsk(_question(const ChooseQuestion(['Postgres', 'SQLite']))));
    await tester.tap(find.text('SQLite'));
    expect((answers.single as PickAnswer).index, 1);
  });

  testWidgets('a text question sends the reply, and the next one starts empty', (tester) async {
    final answers = <Answer>[];
    await _pump(tester, PaneAsk(_question(const TextQuestion())), waiting: 2, into: answers);
    await tester.enterText(find.byType(TextField), 'half a reply');
    await _pump(tester, PaneAsk(_question(const TextQuestion(), text: 'And the second?', episode: 1)), into: answers);
    expect(tester.widget<TextField>(find.byType(TextField)).controller?.text, isEmpty);
    await tester.enterText(find.byType(TextField), 'yes');
    await tester.pump();
    await tester.tap(find.text('Send'));
    expect((answers.single as ReplyAnswer).text, 'yes');
  });

  testWidgets('an unreadable question shows the tail and what leads to the answer', (tester) async {
    await _pump(
      tester,
      PaneAsk(_question(const UnreadableQuestion(['? pick one']))),
      trailing: const AtButton(label: 'Show raw', look: ButtonLook.ghost),
    );
    expect(find.text("Its question couldn't be read."), findsOneWidget);
    expect(find.text('? pick one'), findsOneWidget);
    expect(find.text('Show raw'), findsOneWidget);
  });

  testWidgets('a secret is typed only where the terminal is', (tester) async {
    const kind = SecretQuestion(need: 'your sudo password', lines: ['[sudo] password:']);
    await _pump(tester, PaneAsk(_question(kind)));
    expect(find.text('codex-2 needs your sudo password.'), findsOneWidget);
    expect(find.text('// type it in the terminal'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    await _pump(tester, PaneAsk(_question(kind)), typeSecret: true);
    expect(find.byType(TextField), findsOneWidget);
  });

  testWidgets('nothing answers while it is not live', (tester) async {
    final answers = await _pump(tester, const HoldAsk('Delete the uploads?'), live: false);
    await tester.tap(find.text('Allow'));
    await tester.tap(find.text('Deny'));
    expect(answers, isEmpty);
  });
}
