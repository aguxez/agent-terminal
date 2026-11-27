import 'package:agent_terminal/design/theme.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

List<Color> _colours(AtPalette p) => [
      p.bg, p.tile, p.paper, p.line, p.ink, p.ink2, p.inkSoft, p.inkHover, p.mu, p.muInv, p.dim,
      p.acc, p.accHover, p.accInk, p.accText, p.need, p.needInk,
      p.stWorking, p.stDone, p.stIdle, p.stFailed, p.scrim,
    ];

/// Colours [p] has and [other] does not: on a screen drawn in [other], they
/// were kept from before a switch.
Set<Color> only(AtPalette p, AtPalette other) => _colours(p).toSet().difference(_colours(other).toSet());

/// Every colour the screen draws as text, text background, fill or border.
Iterable<Color> drawn(WidgetTester tester) sync* {
  Iterable<Color> span(InlineSpan s) sync* {
    if (s.style?.color case final c?) yield c;
    if (s.style?.backgroundColor case final c?) yield c;
    if (s is TextSpan) {
      for (final child in s.children ?? const <InlineSpan>[]) {
        yield* span(child);
      }
    }
  }

  for (final w in tester.allWidgets) {
    switch (w) {
      case RichText(:final text):
        yield* span(text);
      case ColoredBox(:final color):
        yield color;
      case DecoratedBox(decoration: BoxDecoration(:final color, :final border)):
        if (color != null) yield color;
        if (border case Border(:final top, :final bottom, :final left, :final right)) {
          for (final side in [top, bottom, left, right]) {
            if (side.style != BorderStyle.none) yield side.color;
          }
        }
      case Material(:final color?):
        yield color;
    }
  }
}

/// [app] switched light, dark and back while open (decision BZ): each time
/// nothing is left from the other palette. With [darkPath], the dark state is
/// written there as a screenshot.
Future<void> switchesWhileOpen(WidgetTester tester, Widget Function() app, {String? darkPath}) async {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  addTearDown(() => AtColors.current = AtPalette.light);
  Widget at(ThemeChoice choice) => AtTheme(choice: choice, builder: (_) => app());

  await tester.pumpWidget(at(ThemeChoice.light));
  await tester.pumpAndSettle();
  expect(drawn(tester).where(only(AtPalette.dark, AtPalette.light).contains).toSet(), isEmpty);

  await tester.pumpWidget(at(ThemeChoice.dark));
  await tester.pumpAndSettle();
  final stale = drawn(tester).where(only(AtPalette.light, AtPalette.dark).contains).toSet();
  expect(stale, isEmpty, reason: 'light colours left after the switch: $stale');
  expect(drawn(tester), contains(AtPalette.dark.ink));
  if (darkPath != null) await expectLater(find.byType(MaterialApp), matchesGoldenFile(darkPath));

  await tester.pumpWidget(at(ThemeChoice.light));
  await tester.pumpAndSettle();
  final back = drawn(tester).where(only(AtPalette.dark, AtPalette.light).contains).toSet();
  expect(back, isEmpty, reason: 'dark colours left after switching back: $back');
}
