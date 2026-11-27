import 'package:agent_terminal/screens/fold_slot.dart';
import 'package:agent_terminal/screens/page_turn.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('a page turn that plays on mount reads reduced motion without an error', (tester) async {
    await tester.pumpWidget(
      const Directionality(textDirection: TextDirection.ltr, child: PageTurn(child: Text('page'))),
    );
    expect(tester.takeException(), isNull);
    await tester.pumpAndSettle();
    expect(find.text('page'), findsOneWidget);
  });

  testWidgets('a row folding shut no longer answers a tap', (tester) async {
    var taps = 0;
    Widget slot(Widget? row) => Directionality(
      textDirection: TextDirection.ltr,
      child: Align(alignment: Alignment.topLeft, child: FoldSlot(row: row)),
    );
    final row = GestureDetector(
      onTap: () => taps++,
      child: const SizedBox(width: 200, height: 60, child: Text('Resume')),
    );
    await tester.pumpWidget(slot(row));
    await tester.tap(find.text('Resume'));
    expect(taps, 1);

    await tester.pumpWidget(slot(null));
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.text('Resume'), findsOneWidget);
    await tester.tap(find.text('Resume'), warnIfMissed: false);
    expect(taps, 1);
    await tester.pumpAndSettle();
    expect(find.text('Resume'), findsNothing);
  });
}
