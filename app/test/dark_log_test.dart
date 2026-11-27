import 'package:agent_terminal/design/theme.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/screens/markdown_view.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/long_log.dart';
import 'support/theme_switch.dart';

/// Zen and a channel in dark (decision BZ), the same in both (decision BI).
void main() {
  setUp(forgetMarkdown);

  testWidgets('zen switches while open, inline code and all', (tester) async {
    final state = zenState(zenTurns(3));
    await switchesWhileOpen(tester, () => zenScreen(state), darkPath: '../docs/screens/terminal-zen-dark.png');
  });

  testWidgets('a channel switches while open, inline code and all', (tester) async {
    final state = channelState(8, inOrder: true);
    await switchesWhileOpen(tester, () => channelScreen(state), darkPath: '../docs/screens/channel-dark.png');
  });

  testWidgets('a switch parses each row shown once again, and a rebuild after it parses nothing', (tester) async {
    addTearDown(() => AtColors.current = AtPalette.light);
    final state = zenState(zenTurns(3));
    await tester.pumpWidget(AtTheme(choice: ThemeChoice.light, builder: (_) => zenScreen(state)));
    await tester.pumpAndSettle();
    final light = markdownParses;
    expect(light, greaterThan(0));

    await tester.pumpWidget(AtTheme(choice: ThemeChoice.dark, builder: (_) => zenScreen(state)));
    await tester.pumpAndSettle();
    final dark = markdownParses;
    expect(dark - light, inInclusiveRange(1, light));

    await tester.pumpWidget(AtTheme(choice: ThemeChoice.dark, builder: (_) => zenScreen(state)));
    await tester.pumpAndSettle();
    expect(markdownParses, dark);
  });
}
