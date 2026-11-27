import 'package:agent_terminal/screens/settings.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Widget _settings(VoidCallback onBack) => SettingsScreen(
      pairing: null,
      connection: Connection.live,
      settings: const Settings(),
      buildInfo: 'osewa 0.1.2',
      onBack: onBack,
      onPairAgain: () {},
      onForget: () {},
      onLabels: (_) {},
      onTerminalView: (_) {},
      onTheme: (_) {},
      onKeepAwake: (_) {},
      onNotifyKind: (_, _) {},
      onAnswerWhileLocked: (_) {},
    );

void main() {
  testWidgets('Back on Settings in place of Home returns to Home, not out of the app', (tester) async {
    var open = true;
    await tester.pumpWidget(MaterialApp(
      home: StatefulBuilder(
        builder: (context, setState) => open
            ? _settings(() => setState(() => open = false))
            : const Text('Home'),
      ),
    ));
    expect(find.text('Settings'), findsOneWidget);

    final handled = await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(handled, isTrue);
    expect(find.text('Home'), findsOneWidget);
    expect(find.text('Settings'), findsNothing);
  });

  testWidgets('Back on Settings pushed over a screen pops back to it once', (tester) async {
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(navigatorKey: navigator, home: const Text('Terminal')));
    navigator.currentState?.push(MaterialPageRoute<void>(
      builder: (_) => _settings(() => navigator.currentState?.pop()),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Settings'), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(find.text('Settings'), findsNothing);
    expect(find.text('Terminal'), findsOneWidget);
  });
}
