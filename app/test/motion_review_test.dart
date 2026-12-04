import 'package:agent_terminal/design/style.dart';
import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/canvas/canvas_hold_ring.dart';
import 'package:agent_terminal/screens/level_route.dart';
import 'package:agent_terminal/screens/menu_parts.dart';
import 'package:agent_terminal/screens/strip_tile.dart';
import 'package:agent_terminal/screens/term_dials.dart';
import 'package:agent_terminal/state/term_dials.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/frame.dart';
import 'support/screen_helpers.dart';

/// How far the control around [of] has gone down, one frame after its tap.
Future<double> _pressed(WidgetTester tester, Finder of) async {
  await tester.tap(of);
  await tester.pump();
  final dips = find.ancestor(of: of, matching: find.byType(AnimatedScale));
  final inside = find.descendant(of: of, matching: find.byType(AnimatedScale));
  final found = dips.evaluate().isEmpty ? inside : dips;
  final scale = found.evaluate().isEmpty ? 1.0 : tester.widget<AnimatedScale>(found.first).scale;
  await tester.pumpAndSettle();
  expect(found.evaluate().isEmpty ? 1.0 : tester.widget<AnimatedScale>(found.first).scale, 1);
  return scale;
}

void main() {
  testWidgets('the canvas hold ring leaves on ease-out, not that curve run backwards', (tester) async {
    final at = ValueNotifier<Offset?>(null);
    await tester.pumpWidget(frame(HoldRing(at: at)));
    at.value = const Offset(100, 100);
    await tester.pumpAndSettle();
    at.value = null;
    await tester.pump();
    await tester.pump(AtMotion.tFade ~/ 2);
    final ring = find.descendant(of: find.byType(HoldRing), matching: find.byType(FadeTransition));
    expect(tester.widget<FadeTransition>(ring).opacity.value, lessThan(0.2));
    await tester.pumpAndSettle();
    expect(tester.widget<FadeTransition>(ring).opacity.value, 0);
  });

  testWidgets('a level caught while it is still coming in stays where it was caught', (tester) async {
    phone(tester);
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(navigatorKey: navigator, home: const Material(child: Text('below'))));
    final route = LevelRoute(still: false, page: (_) => const Material(child: Text('level')));
    navigator.currentState!.push(route);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 20));
    final caughtAt = tester.getTopLeft(find.text('level')).dx;
    expect(caughtAt, inExclusiveRange(1, 15));

    final finger = route.swipeAway()!;
    await tester.pump();
    expect(tester.getTopLeft(find.text('level')).dx, closeTo(caughtAt, 0.5));
    finger.update(finger.carried + 50);
    await tester.pump();
    expect(tester.getTopLeft(find.text('level')).dx, closeTo(caughtAt + 50, 0.5));
    finger.cancel();
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text('level')).dx, 0);
  });

  testWidgets('a quick tap on an agent tile is seen going down', (tester) async {
    await tester.pumpWidget(frame(Center(
      child: StripTile(
        agent: const TileAgent(id: 'w1:p1', name: 'codex', harness: 'codex', status: AgentStatus.working),
        onTap: () {},
      ),
    )));
    expect(await _pressed(tester, find.byType(StripTile)), 0.97);
  });

  testWidgets('a quick tap on a term dial is seen going down', (tester) async {
    phone(tester);
    await tester.pumpWidget(frame(Align(
      alignment: Alignment.bottomCenter,
      child: TermDials(choice: dialDefaults, remembered: dialDefaults, box: const SizedBox(height: 48), onChanged: (_) {}),
    )));
    expect(await _pressed(tester, find.byKey(const ValueKey('dial done'))), 0.97);
  });

  testWidgets('a menu row and a level way back press as the design draws them', (tester) async {
    var taps = 0;
    await tester.pumpWidget(frame(Column(children: [
      MenuRow(name: 'New agent', action: '›', semanticsLabel: 'New agent', onTap: () => taps++),
      MenuBack(label: 'Back', onTap: () => taps++),
    ])));
    expect(await _pressed(tester, find.text('New agent')), 0.97);
    expect(
      await _pressed(tester, find.byWidgetPredicate((w) => w is Glyph && w.shape == GlyphShape.back)),
      0.97,
    );
    expect(taps, 2);
  });

  testWidgets('a disabled menu row stays still', (tester) async {
    await tester.pumpWidget(frame(const Column(children: [
      MenuRow(name: 'New agent', action: '›', semanticsLabel: 'New agent'),
    ])));
    expect(await _pressed(tester, find.text('New agent')), 1);
  });

  testWidgets('a control that goes dead under a finger comes back up', (tester) async {
    final live = ValueNotifier(true);
    await tester.pumpWidget(frame(_Dies(live)));
    final finger = await tester.startGesture(tester.getCenter(find.byType(Pressable)));
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(_scale(tester), 0.97);
    live.value = false;
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(_scale(tester), 1);
    await finger.up();
  });

  testWidgets('a quick tap that turns its own control off is still seen going down', (tester) async {
    final live = ValueNotifier(true);
    await tester.pumpWidget(frame(_Dies(live, onTap: () => live.value = false)));
    expect(await _pressed(tester, find.byType(Text)), 0.97);
  });
}

double _scale(WidgetTester tester) => tester.widget<AnimatedScale>(find.byType(AnimatedScale)).scale;

/// A control that is off once [live] says so.
class _Dies extends StatelessWidget {
  const _Dies(this.live, {this.onTap});

  final ValueNotifier<bool> live;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Center(
        child: ValueListenableBuilder<bool>(
          valueListenable: live,
          builder: (_, on, _) => Pressable(
            onTap: on ? onTap ?? () {} : null,
            child: const SizedBox(width: 100, height: 48, child: Text('go')),
          ),
        ),
      );
}
