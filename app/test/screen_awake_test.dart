import 'dart:async';

import 'package:agent_terminal/screen_awake.dart';
import 'package:agent_terminal/screens/settings.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final class _Light implements ScreenLight {
  final calls = <bool>[];

  @override
  Future<void> keepOn({required bool on}) async => calls.add(on);
}

Route<void> _page(String? name) => PageRouteBuilder<void>(
      settings: RouteSettings(name: name),
      pageBuilder: (_, _, _) => const SizedBox.expand(),
    );

void main() {
  test('only a terminal in front, with the setting on, keeps the screen on', () {
    expect(keepAwake(setting: true, frontPage: terminalRoute), isTrue);
    expect(keepAwake(setting: false, frontPage: terminalRoute), isFalse);
    expect(keepAwake(setting: true, frontPage: '/'), isFalse);
    expect(keepAwake(setting: true, frontPage: null), isFalse);
  });

  test('the light hears only changes', () {
    final light = _Light();
    final awake = ScreenAwake(light);
    awake.update(setting: true, frontPage: '/');
    awake.update(setting: true, frontPage: terminalRoute);
    awake.update(setting: true, frontPage: terminalRoute);
    awake.update(setting: false, frontPage: terminalRoute);
    awake.update(setting: true, frontPage: terminalRoute);
    awake.update(setting: true, frontPage: null);
    expect(light.calls, [true, false, true, false]);
  });

  test('the setting is off by default and survives a round trip', () {
    expect(const Settings().keepAwake, isFalse);
    expect(Settings.fromJson(const {}).keepAwake, isFalse);
    expect(Settings.fromJson(const Settings(keepAwake: true).toJson()).keepAwake, isTrue);
  });

  testWidgets('Settings has the switch under display, off until tapped', (tester) async {
    var settings = const Settings();
    await tester.pumpWidget(MaterialApp(
      home: StatefulBuilder(
        builder: (context, setState) => SettingsScreen(
          pairing: null,
          connection: Connection.live,
          settings: settings,
          buildInfo: 'osewa 0.1.2',
          onBack: () {},
          onPairAgain: () {},
          onForget: () {},
          onLabels: (_) {},
          onTerminalView: (_) {},
          onTheme: (_) {},
          onKeepAwake: (on) => setState(() => settings = settings.copyWith(keepAwake: on)),
          onNotifyKind: (_, _) {},
          onAnswerWhileLocked: (_) {},
        ),
      ),
    ));
    expect(find.text('Keep screen on'), findsOneWidget);
    expect(find.text('While a terminal is open, zen or raw.'), findsOneWidget);
    expect(settings.keepAwake, isFalse);
    await tester.tap(find.byWidgetPredicate((w) => w is Semantics && w.properties.label == 'Keep screen on' && w.properties.toggled != null));
    await tester.pumpAndSettle();
    expect(settings.keepAwake, isTrue);
  });

  testWidgets('sheets keep the terminal in front; a page over it or Home does not', (tester) async {
    final pages = PageWatch();
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(
      navigatorKey: nav,
      navigatorObservers: [pages],
      home: const SizedBox.expand(),
    ));
    expect(pages.front.value, '/');

    unawaited(nav.currentState!.push(_page(terminalRoute)));
    await tester.pumpAndSettle();
    expect(pages.front.value, terminalRoute);

    unawaited(showModalBottomSheet<void>(
      context: nav.currentContext!,
      builder: (_) => const SizedBox(height: 100),
    ));
    await tester.pumpAndSettle();
    expect(pages.front.value, terminalRoute);
    nav.currentState!.pop();
    await tester.pumpAndSettle();
    expect(pages.front.value, terminalRoute);

    // Settings over a terminal (its voice note links there).
    unawaited(nav.currentState!.push(_page(null)));
    await tester.pumpAndSettle();
    expect(pages.front.value, isNull);
    nav.currentState!.pop();
    await tester.pumpAndSettle();
    expect(pages.front.value, terminalRoute);

    // Switching panes replaces one terminal with the next.
    unawaited(nav.currentState!.pushReplacement(_page(terminalRoute)));
    await tester.pumpAndSettle();
    expect(pages.front.value, terminalRoute);

    nav.currentState!.pop();
    await tester.pumpAndSettle();
    expect(pages.front.value, '/');
  });
}
