/// Long values that never overflow but can be cut without a mark, or lose the
/// part that tells two apart (docs/UI_AUDIT.md, break-ui).
library;

import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/canvas/canvas_head.dart';
import 'package:agent_terminal/screens/conversation.dart';
import 'package:agent_terminal/screens/goal_view.dart';
import 'package:agent_terminal/screens/home.dart';
import 'package:agent_terminal/screens/markdown_view.dart';
import 'package:agent_terminal/screens/media_tiles.dart';
import 'package:agent_terminal/screens/question_controls.dart';
import 'package:agent_terminal/screens/quiet_lines.dart';
import 'package:agent_terminal/screens/slash_list.dart';
import 'package:agent_terminal/screens/terminal.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/frame.dart';
import 'support/worst_case.dart';

Future<void> _phone(WidgetTester tester, Widget child, {Size size = const Size(320, 640), double scale = 2}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  await tester.pumpWidget(frame(child, still: true));
  await tester.pump(const Duration(seconds: 1));
}

RenderParagraph _drawn(WidgetTester tester, Finder finder) => tester.renderObject<RenderParagraph>(
      find.descendant(of: finder, matching: find.byType(RichText), matchRoot: true).first,
    );

/// The words of [finder] are all on screen: none lost to a line limit, a box too
/// short for them or an edge.
void _whole(WidgetTester tester, Finder finder) {
  final paragraph = _drawn(tester, finder);
  expect(paragraph.didExceedMaxLines, isFalse);
  expect(paragraph.size.height, greaterThanOrEqualTo(paragraph.getMaxIntrinsicHeight(paragraph.size.width) - 0.5));
  final box = tester.getRect(finder);
  expect(box.left, greaterThanOrEqualTo(0));
  expect(box.right, lessThanOrEqualTo(tester.view.physicalSize.width));
}

int _linesOf(WidgetTester tester, Finder finder) {
  final paragraph = _drawn(tester, finder);
  return paragraph
      .getBoxesForSelection(TextSelection(baseOffset: 0, extentOffset: paragraph.text.toPlainText().length))
      .map((box) => box.top.round())
      .toSet()
      .length;
}

Widget _goal(AppState state) => GoalScreen(
      state: state,
      workspaceId: 'w1',
      goalId: '1284',
      onBack: () {},
      onOpenAgent: (_) {},
      onOpenTerminal: (_) {},
      onWatch: (_) {},
      onUnwatch: (_) {},
      onPost: (_, _, {required thread, mentions = const [], media = const [], resume = false, agrees, hardline}) => true,
      onResume: (_, _) => true,
      onRetryPost: (_) {},
      onDeletePost: (_) {},
      onRetry: () {},
      readAt: (_, _) => null,
      onRead: (_, _, _) {},
      onReadOlder: (_) {},
    );

Widget _terminal(AppState state) => TerminalScreen(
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

void main() {
  testWidgets('the goal\'s number stays whole beside a long workspace name', (tester) async {
    await _phone(tester, _goal(worstState()));
    final rail = find.textContaining('› #1284', findRichText: true).first;
    _whole(tester, rail);
  });

  testWidgets('a five-digit task number is drawn whole', (tester) async {
    await _phone(tester, _goal(worstState()), size: const Size(412, 915), scale: 1);
    final log = find.descendant(of: find.byType(LazyLog), matching: find.byType(Scrollable)).first;
    final plan = find.textContaining('// tasks ·');
    await tester.scrollUntilVisible(plan, -200, scrollable: log);
    await tester.ensureVisible(plan);
    await tester.pumpAndSettle();
    await tester.tap(plan);
    await tester.pumpAndSettle();
    _whole(tester, find.text('#12846'));
  });

  testWidgets('a tenth option\'s number stays on one line at large text', (tester) async {
    await _phone(
      tester,
      SingleChildScrollView(
        child: QuestionControls(
          question: Question(pane: 'w1:p1', episode: 1, text: 'Which?', kind: ChooseQuestion([for (var i = 1; i <= 10; i++) 'Option $i'])),
          agent: 'claude',
          onAnswer: (_) {},
        ),
      ),
    );
    expect(_linesOf(tester, find.text('10')), 1);
  });

  testWidgets('zen\'s breadcrumb keeps the tab and agent beside a long workspace name', (tester) async {
    await _phone(tester, _terminal(worstState()), size: const Size(412, 915), scale: 1);
    _whole(tester, find.textContaining('› tab 1 › claude 01', findRichText: true));
  });

  testWidgets('a result that stops fitting at large text can still be unfolded', (tester) async {
    var open = false;
    await _phone(
      tester,
      Align(
        alignment: Alignment.topLeft,
        child: QuietResult(verb: 'result', text: 'merged as pull request 214', open: false, onChanged: (now) => open = now),
      ),
      size: const Size(412, 915),
    );
    expect(_linesOf(tester, find.text('result')), 1);
    await tester.tap(find.byType(QuietResult));
    await tester.pump();
    expect(open, isTrue);
  });

  testWidgets('a reply long only at large text folds', (tester) async {
    final text = List.filled(9, 'Nine short paragraphs of forty letters.').join('\n\n').replaceAll('letters.', 'letters, no more.');
    await _phone(
      tester,
      SingleChildScrollView(child: ReplyText(text: text, foldable: true)),
      size: const Size(320, 640),
    );
    expect(find.byType(FoldLink), findsOneWidget);
  });

  testWidgets('a three-digit list marker stays on one line at large text', (tester) async {
    await _phone(tester, SingleChildScrollView(child: MarkdownView([for (var i = 1; i <= 100; i++) '$i. item'].join('\n'))));
    expect(_linesOf(tester, find.text('100.')), 1);
  });

  testWidgets('a long skill name leaves its description room', (tester) async {
    await _phone(
      tester,
      SlashList(
        rows: slashRows(
          commands: const [
            SlashCommand(name: 'northwind-holdings:booking-platform-release-checklist', description: 'cuts a release', kind: SlashKind.skill),
          ],
          query: '',
          recent: const [],
        ),
        query: '',
        selected: 0,
        onPick: (_) {},
      ),
      size: const Size(412, 915),
      scale: 1,
    );
    expect(tester.getSize(find.text('cuts a release')).width, greaterThan(60));
  });

  testWidgets('a tool\'s verb is never broken across lines', (tester) async {
    final state = worstState(extra: [
      {
        'type': 'turns',
        'pane': 'w1:p1',
        'from': 0,
        'turns': [
          {'kind': 'tool', 'verb': 'searched', 'title': 'booking'},
          {'kind': 'agent', 'text': 'done', 'complete': true},
        ],
      },
    ]);
    await _phone(tester, _terminal(state), size: const Size(412, 915));
    expect(_linesOf(tester, find.text('searched')), 1);
  });

  testWidgets('a file\'s tile holds its name at large text', (tester) async {
    const file = FileInfo(name: longFile, bytes: 25000000);
    await _phone(
      tester,
      Builder(
        builder: (context) => Align(
          alignment: Alignment.topLeft,
          child: SizedBox(width: 156, height: FileTile.heightFor(MediaQuery.textScalerOf(context)), child: const FileTile(file: file, ext: 'pdf')),
        ),
      ),
    );
    final name = _drawn(tester, find.text(longFile));
    expect(name.size.height, greaterThanOrEqualTo(AtType.textSm * 2));
    expect(tester.getRect(find.text(longFile)).bottom, lessThanOrEqualTo(tester.getRect(find.byType(FileTile)).bottom - 8));
  });

  testWidgets('the canvas head keeps the workspace\'s name beside its keys', (tester) async {
    await _phone(
      tester,
      Align(
        alignment: Alignment.topCenter,
        child: CanvasHead(where: '// devbox [ pi ]', name: longLabel, onBack: () {}, moved: 12, onWaiting: () {}, onFit: () {}),
      ),
    );
    expect(tester.getSize(find.text(longLabel)).width, greaterThanOrEqualTo(96));
  });

  testWidgets('Home says offline in full beside a long session name', (tester) async {
    await _phone(
      tester,
      HomeScreen(
        state: worstState(connection: Connection.offline),
        onOpenWorkspace: (_) {},
        onWorkspaceMenu: (_) {},
        onOpenQuestion: (_, _) {},
        onOpenAgent: (_) {},
        onHomeMenu: () {},
        onSettings: () {},
        onRetry: () {},
        onPairAgain: () {},
      ),
    );
    _whole(tester, find.text('// offline'));
    expect(_linesOf(tester, find.text('// offline')), 1);
    _whole(tester, find.text('Pair again'));
  });
}
