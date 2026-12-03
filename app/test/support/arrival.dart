import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/screens/menu_parts.dart';
import 'package:agent_terminal/screens/question_block.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// The blur-in on the question block's contents.
final arrival = find.descendant(of: find.byType(QuestionBlock), matching: find.byType(BlurIn));

/// How far the arriving contents have come in: null where they are drawn
/// plain, with no blur-in at all.
double? arrived(WidgetTester tester) {
  if (arrival.evaluate().isEmpty) return null;
  final fade = find.descendant(of: arrival, matching: find.byType(Opacity));
  return fade.evaluate().isEmpty ? 1 : tester.widget<Opacity>(fade.first).opacity;
}

/// The block's own edge, found around the blur: it must not come in with it.
final frameAroundArrival = find.ancestor(
  of: arrival,
  matching: find.byWidgetPredicate((widget) =>
      widget is Container &&
      widget.decoration is BoxDecoration &&
      (widget.decoration! as BoxDecoration).color == AtColors.paper),
);
