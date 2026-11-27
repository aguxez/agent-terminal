import 'package:agent_terminal/design/theme.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/screens/settings.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:at_native/at_native.dart' show TerminalPalette, terminalPalette, useTerminalPalette;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Reads the palette in build and is const, so only the tree-wide redraw can
/// bring it a new colour.
class _Swatch extends StatelessWidget {
  const _Swatch();

  @override
  Widget build(BuildContext context) => ColoredBox(color: AtColors.bg, child: const SizedBox.expand());
}

Color _swatch(WidgetTester tester) =>
    tester.widget<ColoredBox>(find.descendant(of: find.byType(_Swatch), matching: find.byType(ColoredBox))).color;

Widget _themed(ThemeChoice choice) => AtTheme(
      choice: choice,
      builder: (_) => const Directionality(textDirection: TextDirection.ltr, child: _Swatch()),
    );

void main() {
  tearDown(() {
    AtColors.current = AtPalette.light;
    useTerminalPalette(TerminalPalette.light);
  });

  test('appearance is stored, and defaults to system', () {
    expect(const Settings().theme, ThemeChoice.system);
    final dark = const Settings().copyWith(theme: ThemeChoice.dark);
    expect(Settings.fromJson(dark.toJson()).theme, ThemeChoice.dark);
    expect(Settings.fromJson(const {}).theme, ThemeChoice.system);
    expect(Settings.fromJson(const {'theme': 'sepia'}).theme, ThemeChoice.system);
  });

  test('system follows the phone; light and dark ignore it', () {
    expect(paletteFor(ThemeChoice.system, Brightness.dark), same(AtPalette.dark));
    expect(paletteFor(ThemeChoice.system, Brightness.light), same(AtPalette.light));
    expect(paletteFor(ThemeChoice.light, Brightness.dark), same(AtPalette.light));
    expect(paletteFor(ThemeChoice.dark, Brightness.light), same(AtPalette.dark));
  });

  test('dark keeps the orange and yellow fills and their dark ink', () {
    expect(AtPalette.dark.acc, AtPalette.light.acc);
    expect(AtPalette.dark.need, AtPalette.light.need);
    expect(AtPalette.dark.accInk, AtPalette.light.accInk);
    expect(AtPalette.dark.needInk, AtPalette.light.needInk);
    expect(AtPalette.dark.bg, const Color(0xFF121211));
    expect(AtPalette.dark.ink, AtPalette.light.bg);
  });

  testWidgets('a pick redraws what is already on screen', (tester) async {
    await tester.pumpWidget(_themed(ThemeChoice.light));
    expect(_swatch(tester), AtPalette.light.bg);

    await tester.pumpWidget(_themed(ThemeChoice.dark));
    expect(_swatch(tester), AtPalette.dark.bg);
    expect(terminalPalette, same(TerminalPalette.dark), reason: 'the raw terminal follows');

    await tester.pumpWidget(_themed(ThemeChoice.light));
    expect(_swatch(tester), AtPalette.light.bg);
    expect(terminalPalette, same(TerminalPalette.light));
  });

  testWidgets('system switches when the phone does', (tester) async {
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
    await tester.pumpWidget(_themed(ThemeChoice.system));
    expect(_swatch(tester), AtPalette.light.bg);

    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    await tester.pump();
    expect(_swatch(tester), AtPalette.dark.bg);
  });

  testWidgets('the status bar icons read on the palette, over MaterialApp', (tester) async {
    // MaterialApp sets the bars from its own (light) ThemeData on every build;
    // the app's region must win, or dark gets dark icons.
    Widget app(ThemeChoice choice) => AtTheme(
          choice: choice,
          builder: (_) => MaterialApp(theme: ThemeData(useMaterial3: false), home: const _Swatch()),
        );
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;

    await tester.pumpWidget(app(ThemeChoice.dark));
    expect(SystemChrome.latestStyle?.statusBarIconBrightness, Brightness.light);
    expect(SystemChrome.latestStyle?.systemNavigationBarColor, AtPalette.dark.bg);

    await tester.pumpWidget(app(ThemeChoice.light));
    expect(SystemChrome.latestStyle?.statusBarIconBrightness, Brightness.dark);
    expect(SystemChrome.latestStyle?.systemNavigationBarColor, AtPalette.light.bg);

    await tester.pumpWidget(app(ThemeChoice.system));
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    await tester.pump();
    expect(SystemChrome.latestStyle?.statusBarIconBrightness, Brightness.light);
  });

  testWidgets('Settings opens // display with Appearance, and a pick reports it', (tester) async {
    ThemeChoice? picked;
    await tester.pumpWidget(MaterialApp(
      home: SettingsScreen(
        pairing: null,
        connection: Connection.live,
        settings: const Settings(),
        buildInfo: 'osewa 0.1.2',
        onBack: () {},
        onPairAgain: () {},
        onForget: () {},
        onLabels: (_) {},
        onTerminalView: (_) {},
        onTheme: (theme) => picked = theme,
        onKeepAwake: (_) {},
        onNotifyKind: (_, _) {},
        onAnswerWhileLocked: (_) {},
      ),
    ));
    expect(find.text('Appearance'), findsOneWidget);
    expect(find.text('System follows the phone.'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Appearance')).dy,
      lessThan(tester.getTopLeft(find.text('Labels')).dy),
    );

    await tester.tap(find.text('dark'));
    expect(picked, ThemeChoice.dark);
  });
}
