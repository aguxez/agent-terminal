import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/markdown_view.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/long_log.dart';

/// The guards of docs/PERFORMANCE.md: what a long log costs must not grow with
/// its length, and what does not touch it must not rebuild it. The numbers are
/// counts of widgets and parses, not times, so they hold on any machine.

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

MarkdownView _firstMarkdown(WidgetTester tester) => tester.widget<MarkdownView>(find.byType(MarkdownView).last);

void main() {
  group('a long log builds about a screenful', () {
    testWidgets('a channel of 1,000 entries', (tester) async {
      _phone(tester);
      await tester.pumpWidget(channelScreen(channelState(1000, inOrder: true)));
      await tester.pumpAndSettle();
      expect(find.byType(MarkdownView).evaluate().length, lessThan(30));
      expect(tester.allElements.length, lessThan(4000), reason: 'main built 66,576 elements for this log');
    });

    testWidgets('a zen log of 600 turns', (tester) async {
      _phone(tester);
      await tester.pumpWidget(zenScreen(zenState(zenTurns(600))));
      await tester.pumpAndSettle();
      expect(find.byType(MarkdownView).evaluate().length, lessThan(30));
      expect(tester.allElements.length, lessThan(2500));
    });
  });

  group('what does not touch the log leaves its rows alone', () {
    testWidgets('the channel: another slice of the state, and typing', (tester) async {
      _phone(tester);
      final state = channelState(1000, inOrder: true);
      await tester.pumpWidget(channelScreen(state));
      await tester.pumpAndSettle();
      final parsed = markdownParses;
      final row = _firstMarkdown(tester);

      await tester.pumpWidget(channelScreen(state.copyWith(refused: 'not the log')));
      await tester.pump();
      expect(_firstMarkdown(tester), same(row), reason: 'the same rows, not new ones laid out again');
      expect(markdownParses, parsed);

      await tester.enterText(find.byType(EditableText), 'half a thought');
      await tester.pump();
      expect(_firstMarkdown(tester), same(row));
      expect(markdownParses, parsed);
    });

    testWidgets('zen: another slice of the state', (tester) async {
      _phone(tester);
      final state = zenState(zenTurns(600));
      await tester.pumpWidget(zenScreen(state));
      await tester.pumpAndSettle();
      final parsed = markdownParses;
      final row = _firstMarkdown(tester);

      await tester.pumpWidget(zenScreen(state.copyWith(refused: 'not the log')));
      await tester.pump();
      expect(_firstMarkdown(tester), same(row));
      expect(markdownParses, parsed);
    });
  });

  group('new output costs what it adds', () {
    testWidgets('a channel entry at the end parses only itself', (tester) async {
      _phone(tester);
      final state = channelState(1000, inOrder: true);
      await tester.pumpWidget(channelScreen(state));
      await tester.pumpAndSettle();
      final parsed = markdownParses;

      await tester.pumpWidget(channelScreen(channelGrew(state, 1, inOrder: true)));
      await tester.pumpAndSettle();
      expect(markdownParses - parsed, lessThanOrEqualTo(2));
    });

    testWidgets('a zen reply that grows parses its own text and nothing else', (tester) async {
      _phone(tester);
      final turns = zenTurns(600);
      await tester.pumpWidget(zenScreen(zenState(turns)));
      await tester.pumpAndSettle();
      final parsed = markdownParses;

      final grown = [...turns.take(turns.length - 1), const AgentTurn(text: 'still arriving', complete: false)];
      await tester.pumpWidget(zenScreen(zenState(grown)));
      await tester.pumpAndSettle();
      expect(markdownParses - parsed, lessThanOrEqualTo(2));
    });

    testWidgets('a zen reply that grows is not measured for the fold', (tester) async {
      _phone(tester);
      final turns = zenTurns(600);
      await tester.pumpWidget(zenScreen(zenState(turns)));
      await tester.pumpAndSettle();

      for (var i = 0; i < 3; i++) {
        final grown = [...turns.take(turns.length - 1), AgentTurn(text: 'still arriving ${'more ' * i}', complete: false)];
        final measured = markdownMeasures;
        await tester.pumpWidget(zenScreen(zenState(grown)));
        await tester.pumpAndSettle();
        expect(markdownMeasures, measured, reason: 'the last reply never folds, so its text is laid out once, by the log');
      }
    });
  });

  group('selecting text in a long log', () {
    for (final (name, screen, text) in [
      ('zen', () => zenScreen(zenState(zenTurns(600))), 'migration'),
      ('channel', () => channelScreen(channelState(1000, inOrder: true)), 'migration'),
    ]) {
      testWidgets('$name keeps a selection while its row scrolls out of view and back', (tester) async {
        _phone(tester);
        String? copied;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') copied = (call.arguments as Map<Object?, Object?>)['text'] as String?;
          return null;
        });
        await tester.pumpWidget(screen());
        await tester.pumpAndSettle();
        await tester.longPress(find.textContaining(text, findRichText: true).last);
        await tester.pumpAndSettle();

        final scroll = tester.state<ScrollableState>(find.byType(Scrollable).first);
        final home = scroll.position.pixels;
        scroll.position.jumpTo(home - 6000);
        await tester.pumpAndSettle();
        scroll.position.jumpTo(home);
        await tester.pumpAndSettle();

        final inside = find.descendant(of: find.byType(SelectableRegion), matching: find.byType(SelectionContainer));
        Actions.invoke(tester.element(inside.first), CopySelectionTextIntent.copy);
        expect(copied, isNotNull, reason: 'a selected row is kept alive by the selection, as main kept every row');
      });
    }
  });

  testWidgets('a source is parsed once however often its row is built', (tester) async {
    _phone(tester);
    forgetMarkdown();
    final base = markdownParses;
    await tester.pumpWidget(channelScreen(channelState(400, inOrder: true)));
    await tester.pumpAndSettle();
    final opened = markdownParses;
    expect(opened - base, lessThan(40), reason: 'opening at the end builds the end, not the log');
    // Away from the end and back: rows leave the tree and are built again.
    await tester.fling(find.byType(CustomScrollView).first, const Offset(0, 20000), 8000);
    await tester.pumpAndSettle();
    final away = markdownParses;
    expect(away, greaterThan(opened), reason: 'the rows above were new to it');
    await tester.fling(find.byType(CustomScrollView).first, const Offset(0, -40000), 12000);
    await tester.pumpAndSettle();
    expect(markdownParses, away, reason: 'the rows seen before come from the kept parse');
  });
}
