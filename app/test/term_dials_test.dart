import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/state/goal_terms.dart';
import 'package:agent_terminal/state/term_dials.dart';
import 'package:agent_terminal/screens/term_dials.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/frame.dart';
import 'support/screen_helpers.dart';

class _Held extends StatefulWidget {
  const _Held({required this.dials, required this.picked});

  final GlobalKey<TermDialsState> dials;
  final List<TermsChoice> picked;

  @override
  State<_Held> createState() => _HeldState();
}

class _HeldState extends State<_Held> {
  TermsChoice _choice = dialDefaults;

  @override
  Widget build(BuildContext context) => Align(
        alignment: Alignment.bottomCenter,
        child: TermDials(
          key: widget.dials,
          choice: _choice,
          remembered: dialDefaults,
          box: const SizedBox(height: 48),
          onChanged: (next) {
            widget.picked.add(next);
            setState(() => _choice = next);
          },
        ),
      );
}

final _dials = GlobalKey<TermDialsState>();

Future<List<TermsChoice>> _pump(WidgetTester tester, {bool still = false}) async {
  phone(tester);
  final picked = <TermsChoice>[];
  await tester.pumpWidget(frame(_Held(dials: _dials, picked: picked), still: still));
  return picked;
}

Finder _dial(String group) => find.byKey(ValueKey('dial $group'));

Future<void> _hold(WidgetTester tester, String group) async {
  await tester.longPress(_dial(group));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('three keys in order show their values', (tester) async {
    await _pump(tester);
    final lefts = [for (final key in ['done', 'access', 'check back']) tester.getTopLeft(find.text(key)).dx];
    expect(lefts, orderedEquals([...lefts]..sort()));
    for (final value in ['PR for review', 'on the branch', 'no rush']) {
      expect(find.text(value), findsOneWidget);
    }
    expect(find.byKey(const ValueKey('changed')), findsNothing);
  });

  testWidgets('a tap turns a key to its next value and marks it', (tester) async {
    final picked = await _pump(tester);
    await tester.tap(_dial('done'));
    await tester.pumpAndSettle();
    expect(find.text('draft only'), findsOneWidget);
    expect(picked, hasLength(1));
    expect(find.byKey(const ValueKey('changed')), findsOneWidget);
    expect(find.text('// done means'), findsNothing);
  });

  testWidgets('holding a key lists every value, and a pick closes it', (tester) async {
    final picked = await _pump(tester);
    await _hold(tester, 'done');
    expect(picked, isEmpty);
    for (final phrase in [
      '// done means',
      "merge it once it's green",
      'open a PR for me to review',
      'leave it as a draft',
      'just report back',
    ]) {
      expect(find.text(phrase), findsOneWidget);
    }
    await tester.tap(find.text('just report back'));
    await tester.pumpAndSettle();
    expect(find.text('// done means'), findsNothing);
    expect(find.text('report back'), findsOneWidget);
  });

  testWidgets("access's list ends with the lines that always stop", (tester) async {
    await _pump(tester);
    await _hold(tester, 'access');
    expect(
      find.text('always stops: force-push · merge to main · delete data · production or secrets · spending money',
          findRichText: true),
      findsOneWidget,
    );
  });

  testWidgets('a check-back keeps the list and asks when a hard line asks', (tester) async {
    final picked = await _pump(tester);
    await _hold(tester, 'back');
    expect(find.text('// a hard line asks'), findsNothing);
    await tester.tap(find.text("I'll look in 2 hours"));
    await tester.pumpAndSettle();
    expect(find.text('// a hard line asks'), findsOneWidget);
    await tester.tap(find.text('when I check back'));
    await tester.pumpAndSettle();
    expect(find.text('// a hard line asks'), findsNothing);
    expect((picked.last.backMinutes, picked.last.ask), (120, AskWhen.atBack));
  });

  testWidgets('with a list open a tap closes it, or moves it to another key', (tester) async {
    final picked = await _pump(tester);
    await _hold(tester, 'done');
    await tester.tap(_dial('access'));
    await tester.pumpAndSettle();
    expect(find.text('// access'), findsOneWidget);
    await tester.tap(_dial('access'));
    await tester.pumpAndSettle();
    expect(find.text('// access'), findsNothing);
    expect(picked, isEmpty);
  });

  testWidgets('sending closes it, and so does Back', (tester) async {
    await _pump(tester);
    await _hold(tester, 'done');
    _dials.currentState!.close();
    await tester.pumpAndSettle();
    expect(find.text('// done means'), findsNothing);
    await _hold(tester, 'done');
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('// done means'), findsNothing);
    expect(_dial('done'), findsOneWidget);
  });

  testWidgets('a keyboard turns with Enter, lists with ArrowUp and leaves with Escape', (tester) async {
    final picked = await _pump(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(picked.single.done.name, 'draft');
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(find.text('// done means'), findsOneWidget);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'done draft');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('// done means'), findsNothing);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'done');
  });

  testWidgets('a keyboard keeps its place in a list that stays open', (tester) async {
    final picked = await _pump(tester);
    for (var i = 0; i < 3; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(picked.single.backMinutes, 30);
    expect(find.text('// a hard line asks'), findsOneWidget);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'back 30');
  });

  testWidgets('a held key fills a line for as long as the hold takes', (tester) async {
    await _pump(tester);
    final gesture = await tester.startGesture(tester.getCenter(_dial('done')));
    await tester.pump();
    await tester.pump(AtMotion.tHold ~/ 2);
    final line = find.descendant(of: _dial('done'), matching: find.byKey(const ValueKey('hold line')));
    expect(tester.widget<FractionallySizedBox>(line).widthFactor, closeTo(0.5, 0.1));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(tester.widget<FractionallySizedBox>(line).widthFactor, 0);
  });

  testWidgets('with reduced motion the list is there at once', (tester) async {
    await _pump(tester, still: true);
    await tester.longPress(_dial('done'));
    await tester.pump();
    expect(find.text('// done means'), findsOneWidget);
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('each key says what it holds and how to change it', (tester) async {
    final handle = tester.ensureSemantics();
    await _pump(tester);
    expect(find.bySemanticsLabel('done means: open a PR for me to review. Tap for the next, hold for all'), findsOneWidget);
    expect(find.bySemanticsLabel('check back: no rush. Tap for the next, hold for all'), findsOneWidget);
    handle.dispose();
  });
}
