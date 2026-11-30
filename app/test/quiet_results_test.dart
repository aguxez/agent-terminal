import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/screens/quiet_lines.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/nails_channel.dart';


String _host(int at, String did) => '{"kind":"host","at":$at,"did":$did}';
const _started = '{"kind":"started","lead":"w17:p3G","workers":["w17:pZ1"]}';
String _ended(String name) => '{"kind":"ended","lead":"w17:p3G","worker":"w17:pZ1","name":"$name"}';

const _long =
    'Farmt deleted: nails-development #346, devbox-remote-infra #132 and #133 merged; devbox service, files and slots 8453/8454 removed.';

final _log = [
  nailsGoal('2968', 1795340000, 'Ship decision BW and send me the APK.', 'done',
      tasks: 3, lead: nailsAgent('w17:p3G', 'hermes-2'), closed: '{"by":"lead","name":"claude 04"}', result: 'Merged.'),
  nailsGoal('3073', 1795340100, 'Delete Farmt and free its devbox slots.', 'done',
      tasks: 3, lead: nailsAgent('w17:p3G', 'hermes-2'), closed: '{"by":"lead","name":"claude 04"}', result: _long),
  _host(1795340200, _started),
  _host(1795340260, _ended('hermes 03')),
  nailsGoal('23', 1795340300, 'Reminder email before each booking.', 'working', tasks: 4, lead: nailsAgent('w17:p3G', 'hermes-2')),
];

void main() {
  testWidgets('a finished goal leaves one muted line with a chevron; a tap unfolds it in place and folds it again',
      (tester) async {
    nailsPhone(tester);
    final semantics = tester.ensureSemantics();
    await tester.pumpWidget(nailsScreen(nailsState(_log)));
    await tester.pumpAndSettle();

    final line = find.widgetWithText(QuietResult, _long);
    expect(line, findsOneWidget);
    Text text() => tester.widget<Text>(find.descendant(of: line, matching: find.text(_long)));
    expect(text().maxLines, 1);
    expect(text().style?.color, AtColors.mu);
    final folded = tester.getSize(line).height;
    expect(folded, 44 - 0, reason: 'a 44px target, one line');
    expect(find.descendant(of: line, matching: find.byType(CustomPaint)), findsWidgets, reason: 'the chevron');

    final under = tester.getTopLeft(find.text('Delete Farmt and free its devbox slots.')).dy;
    await tester.tap(line);
    await tester.pump();
    expect(text().maxLines, isNull);
    expect(text().style?.color, AtColors.inkSoft);
    expect(tester.getSize(line).height, greaterThan(folded));
    expect(tester.getTopLeft(find.text('Delete Farmt and free its devbox slots.')).dy, under, reason: 'the row above stays');

    await tester.tap(line);
    await tester.pump();
    expect(text().maxLines, 1);
    expect(tester.getSize(line).height, folded);
    semantics.dispose();
  });

  testWidgets('the goal row above its result still opens the thread; the result does not', (tester) async {
    nailsPhone(tester);
    await tester.pumpWidget(nailsScreen(nailsState(_log)));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(QuietResult, _long));
    await tester.pump();
    expect(find.text('nails › channel'), findsOneWidget);
    await tester.tap(find.text('#3073'));
    await tester.pumpAndSettle();
    expect(find.text('nails › #3073'), findsOneWidget);
  });

  testWidgets('a result that fits its line has no chevron and no tap', (tester) async {
    nailsPhone(tester);
    await tester.pumpWidget(nailsScreen(nailsState(_log)));
    await tester.pumpAndSettle();
    final line = find.widgetWithText(QuietResult, 'Merged.');
    expect(line, findsOneWidget);
    expect(find.descendant(of: line, matching: find.byType(CustomPaint)), findsNothing);
    await tester.tap(line);
    await tester.pump();
    expect(tester.widget<Text>(find.descendant(of: line, matching: find.text('Merged.'))).maxLines, 1);
  });

  testWidgets('a failed goal folds its reason the same way', (tester) async {
    nailsPhone(tester);
    const reason = 'its lead did not start because hermes exited before its first prompt and left nothing to resume';
    await tester.pumpWidget(nailsScreen(nailsState([
      nailsGoal('30', 1795340000, 'Send the reminder by SMS.', 'failed', tasks: 1, result: reason),
    ])));
    await tester.pumpAndSettle();
    final line = find.widgetWithText(QuietResult, reason);
    expect(find.descendant(of: line, matching: find.text('reason')), findsOneWidget);
    await tester.tap(line);
    await tester.pump();
    expect(tester.widget<Text>(find.descendant(of: line, matching: find.text(reason))).maxLines, isNull);
  });

  testWidgets('host lines in a row fold into one `N updates · time` line that unfolds on a tap', (tester) async {
    nailsPhone(tester);
    await tester.pumpWidget(nailsScreen(nailsState(_log)));
    await tester.pumpAndSettle();
    // The goal's own closing line and the two host lines after it.
    final head = find.textContaining(RegExp(r'^3 updates · '));
    expect(head, findsOneWidget);
    expect(find.text('claude 04 closed #3073'), findsNothing);
    expect(find.text('hermes 02 started codex 01'), findsNothing);

    await tester.tap(head);
    await tester.pump();
    expect(find.text('claude 04 closed #3073'), findsOneWidget);
    expect(find.text('hermes 02 started codex 01'), findsOneWidget);
    expect(find.text('hermes 03 ended · hermes 02 has its work'), findsOneWidget);

    await tester.tap(head);
    await tester.pump();
    expect(find.text('claude 04 closed #3073'), findsNothing);
  });

  testWidgets('a lone host line stays as it is', (tester) async {
    nailsPhone(tester);
    await tester.pumpWidget(nailsScreen(nailsState([
      nailsGoal('23', 1795340300, 'Reminder email.', 'working', tasks: 4, lead: nailsAgent('w17:p3G', 'hermes-2')),
      _host(1795340310, _started),
    ])));
    await tester.pumpAndSettle();
    expect(find.text('hermes 02 started codex 01'), findsOneWidget);
    expect(find.textContaining('updates'), findsNothing);
  });

  testWidgets('an open fold stays open when the log changes under it', (tester) async {
    nailsPhone(tester);
    await tester.pumpWidget(nailsScreen(nailsState(_log)));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining(RegExp(r'^3 updates · ')));
    await tester.pump();
    await tester.pumpWidget(nailsScreen(nailsState([..._log.sublist(0, 4), _host(1795340270, _ended('hermes 04')), _log.last])));
    await tester.pumpAndSettle();
    expect(find.text('claude 04 closed #3073'), findsOneWidget);
    expect(find.textContaining(RegExp(r'^4 updates · ')), findsOneWidget);
  });

  testWidgets('the number column fits #3073 and every row keeps its title where it was', (tester) async {
    nailsPhone(tester);
    await tester.pumpWidget(nailsScreen(nailsState(_log)));
    await tester.pumpAndSettle();
    expect(tester.getSize(find.text('#3073')).height, lessThan(20), reason: 'one line');
    expect(tester.getSize(find.text('#23')).height, lessThan(20));
    expect(tester.getTopLeft(find.text('3 tasks').first).dx, tester.getTopLeft(find.text('4 tasks')).dx);
  });
}
