import 'package:agent_terminal/design/focus_ring.dart';
import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/canvas/dock_panel.dart';
import 'package:agent_terminal/screens/question_controls.dart';
import 'package:agent_terminal/screens/composer.dart';
import 'package:agent_terminal/screens/menu_parts.dart';
import 'package:agent_terminal/screens/photo_viewer.dart';
import 'package:agent_terminal/screens/quiet_lines.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/frame.dart';
import 'support/screen_helpers.dart';

/// How many places Tab stops at before it is back where it started.
Future<int> _stops(WidgetTester tester) async {
  final seen = <FocusNode>{};
  for (var i = 0; i < 30; i++) {
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final node = FocusManager.instance.primaryFocus;
    if (node == null || node is FocusScopeNode || !seen.add(node)) break;
  }
  return seen.length;
}

/// Tabs until the stop is on, or around, [target].
Future<void> _tabTo(WidgetTester tester, Finder target) async {
  for (var i = 0; i < 30; i++) {
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pump();
    final at = FocusManager.instance.primaryFocus?.context;
    if (at == null) continue;
    final stop = find.byElementPredicate((element) => element == at);
    if (find.descendant(of: stop, matching: target).evaluate().isNotEmpty) return;
  }
  fail('Tab never reached $target');
}

/// The colours of the focus rings drawn now: 2px outlines.
List<Color> _rings(WidgetTester tester) => [
      for (final box in tester.widgetList<DecoratedBox>(
        find.descendant(of: find.byType(FocusRing), matching: find.byType(DecoratedBox)),
      ))
        if (box.decoration case BoxDecoration(border: Border(top: BorderSide(width: 2, :final color)))) color,
    ];

void main() {
  testWidgets('a button, a menu row and a way back are each one stop, ringed in ink', (tester) async {
    var sent = 0;
    await tester.pumpWidget(frame(Column(children: [
      AtButton(label: 'Allow', onPressed: () => sent++),
      const AtButton(label: 'Off'),
      MenuRow(name: 'Notify me', action: '', semanticsLabel: 'Notify me', toggled: true, onTap: () {}),
      MenuBack(label: 'Back', onTap: () {}),
    ])));
    expect(await _stops(tester), 3);

    await _tabTo(tester, find.text('Allow'));
    expect(_rings(tester), [AtColors.ink]);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(sent, 1);
  });

  testWidgets('a control already ringed gets no second stop', (tester) async {
    await tester.pumpWidget(frame(Center(
      child: FocusRing(onActivate: () {}, child: AtButton(label: 'Open', onPressed: () {}, expand: false)),
    )));
    expect(await _stops(tester), 1);
  });

  testWidgets('the send key with nothing to send takes no stop', (tester) async {
    await tester.pumpWidget(frame(const Center(child: EnterSlot(onSend: null, sendName: 'Send'))));
    expect(await _stops(tester), 0);
    await tester.pumpWidget(frame(Center(child: EnterSlot(onSend: () {}, sendName: 'Send'))));
    await tester.pumpAndSettle();
    expect(await _stops(tester), 1);
  });

  testWidgets('the photo viewer is walked with Tab, its ring in the paper of its ink ground', (tester) async {
    phone(tester);
    await tester.pumpWidget(frame(Builder(
      builder: (context) => AtButton(label: 'open', onPressed: () => showPhotoViewer(context, [null, null], 0)),
    )));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    final next = find.byWidgetPredicate((w) => w is RotatedBox && w.quarterTurns == 3);
    await _tabTo(tester, next);
    expect(_rings(tester), [AtColors.paper]);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
  });

  testWidgets('picking a thumbnail moves no picture', (tester) async {
    phone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(frame(Builder(
      builder: (context) => AtButton(label: 'open', onPressed: () => showPhotoViewer(context, [null, null], 0)),
    )));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    Rect second() => tester.getRect(find.descendant(of: find.byType(ListView), matching: find.text('photo')).last);
    final before = second();
    await tester.tap(find.bySemanticsLabel(RegExp('^Show photo 2')));
    await tester.pumpAndSettle();
    expect(second(), before);
    semantics.dispose();
  });

  testWidgets('a result line that unfolds presses, and opens from a keyboard or a reader', (tester) async {
    final semantics = tester.ensureSemantics();
    var open = false;
    await tester.pumpWidget(frame(Center(
      child: SizedBox(
        width: 200,
        child: QuietResult(
          verb: 'result',
          text: 'PR #211 merged and the branch is gone, with nothing left behind it',
          open: false,
          onChanged: (value) => open = value,
        ),
      ),
    )));
    expect(
      tester.getSemantics(find.bySemanticsLabel(RegExp('^result:'))),
      isSemantics(isButton: true, hasTapAction: true),
    );

    final press = await tester.startGesture(tester.getCenter(find.byType(QuietResult)));
    await tester.pump(const Duration(milliseconds: 150));
    expect(
      tester.widget<AnimatedScale>(find.descendant(of: find.byType(QuietResult), matching: find.byType(AnimatedScale))).scale,
      0.97,
    );
    await press.cancel();
    await tester.pumpAndSettle();

    await _tabTo(tester, find.textContaining('PR #211'));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(open, isTrue);
    semantics.dispose();
  });

  testWidgets('the hollow ring and the canvas grab bar are the size the design draws', (tester) async {
    await tester.pumpWidget(frame(const Column(children: [StatusDot(hollow: true), DockGrab()])));
    // The ring of `.sdot.reconn`, on a connection line and a head.
    final ring = tester.widget<Container>(find.descendant(of: find.byType(StatusDot), matching: find.byType(Container)));
    expect((ring.decoration! as BoxDecoration).border!.top.width, 1.5);
    final bar = find.descendant(of: find.byType(DockGrab), matching: find.byType(Container));
    expect(tester.getSize(bar), const Size(32, 3));
  });

  testWidgets('an option is numbered in the 12px mono the design draws', (tester) async {
    await tester.pumpWidget(frame(QuestionControls(
      question: const Question(pane: 'w1:p1', episode: 0, text: 'Which?', kind: ChooseQuestion(['this', 'that'])),
      agent: 'hermes',
      onAnswer: (_) {},
    )));
    expect(tester.widget<Text>(find.text('1')).style!.fontSize, 12);
  });

  testWidgets('a switch and Stop answer a screen reader\'s tap', (tester) async {
    final semantics = tester.ensureSemantics();
    var flipped = false;
    var stopped = 0;
    await tester.pumpWidget(frame(Column(children: [
      AtSwitch(label: 'Keep awake', value: false, onChanged: (value) => flipped = value),
      EnterSlot(onSend: null, stop: true, onStop: () => stopped++, name: 'hermes'),
    ])));
    for (final label in ['Keep awake', 'Stop hermes']) {
      final node = tester.getSemantics(find.bySemanticsLabel(label));
      expect(node, isSemantics(hasTapAction: true), reason: label);
      node.owner!.performAction(node.id, SemanticsAction.tap);
      await tester.pump();
    }
    expect(flipped, isTrue);
    expect(stopped, 1);
    semantics.dispose();
  });
}
