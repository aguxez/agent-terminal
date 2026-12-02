import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/strip_tile.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/frame.dart';

TileAgent _agent(AgentStatus? status, {String id = 'w1:p3', String? leads}) =>
    TileAgent(id: id, name: 'codex-2', harness: 'codex', status: status, leads: leads);

Future<void> _pump(WidgetTester tester, TileAgent agent, {bool still = false, VoidCallback? onTap}) => tester.pumpWidget(
      frame(Center(child: StripTile(agent: agent, onTap: onTap ?? () {})), still: still),
    );

double _fill(WidgetTester tester) {
  final fill = find.byKey(const ValueKey('need fill'));
  return fill.evaluate().isEmpty ? 0 : tester.widget<FractionallySizedBox>(fill).widthFactor!;
}

double _edge(WidgetTester tester) {
  final edge = find.byKey(const ValueKey('need edge'));
  return edge.evaluate().isEmpty ? 0 : tester.widget<Opacity>(edge).opacity;
}

double _mark(WidgetTester tester) => tester.widget<Opacity>(find.byKey(const ValueKey('state mark'))).opacity;

void main() {
  testWidgets('a tile first drawn needing you is yellow at once, and still', (tester) async {
    await _pump(tester, _agent(AgentStatus.blocked));
    expect((_fill(tester), _edge(tester)), (1, 1));
    expect(tester.hasRunningAnimations, isFalse);
    expect(tester.getSize(find.byType(StripTile)), const Size.square(AtSizes.hit));
  });

  testWidgets('starting to need you fills from the left, the edge landing after', (tester) async {
    await _pump(tester, _agent(AgentStatus.working));
    await _pump(tester, _agent(AgentStatus.blocked));
    await tester.pump(AtMotion.tStateIn ~/ 2);
    expect(_fill(tester), inExclusiveRange(0, 1));
    expect(_edge(tester), 0);
    await tester.pump(AtMotion.tStateIn ~/ 2);
    expect(_fill(tester), closeTo(1, 0.001));
    expect(_edge(tester), lessThan(1));
    await tester.pumpAndSettle();
    expect((_fill(tester), _edge(tester)), (1, 1));
  });

  testWidgets('answered, it drains and its working mark returns', (tester) async {
    await _pump(tester, _agent(AgentStatus.blocked));
    await _pump(tester, _agent(AgentStatus.working));
    await tester.pump(AtMotion.tStateOut ~/ 2);
    expect(_fill(tester), inExclusiveRange(0, 1));
    expect(_edge(tester), 0);
    expect(_mark(tester), 0);
    await tester.pumpAndSettle();
    expect(_fill(tester), 0);
    expect(_mark(tester), 1);
  });

  testWidgets('answered mid-fill, it drains from where the yellow had come', (tester) async {
    await _pump(tester, _agent(AgentStatus.working));
    await _pump(tester, _agent(AgentStatus.blocked));
    await tester.pump(AtMotion.tStateIn ~/ 2);
    final reached = _fill(tester);
    await _pump(tester, _agent(AgentStatus.working));
    expect(_fill(tester), closeTo(reached, 0.01));
    await tester.pumpAndSettle();
    expect(_fill(tester), 0);
  });

  testWidgets('reduced motion, a lost connection and another agent flip at once', (tester) async {
    await _pump(tester, _agent(AgentStatus.working), still: true);
    await _pump(tester, _agent(AgentStatus.blocked), still: true);
    expect((_fill(tester), _edge(tester)), (1, 1));
    expect(tester.hasRunningAnimations, isFalse);

    await _pump(tester, _agent(null));
    expect(_fill(tester), 0);
    await _pump(tester, _agent(AgentStatus.blocked));
    expect(_fill(tester), 1);
    await _pump(tester, _agent(AgentStatus.working, id: 'w1:p4'));
    expect(_fill(tester), 0);
    expect(tester.hasRunningAnimations, isFalse);
  });

  testWidgets('a lead carries its bar unless it needs you', (tester) async {
    await _pump(tester, _agent(AgentStatus.working, leads: '23'));
    expect(find.byKey(const ValueKey('lead bar')), findsOneWidget);
    await _pump(tester, _agent(AgentStatus.blocked, leads: '23'));
    expect(find.byKey(const ValueKey('lead bar')), findsNothing);
  });

  testWidgets('it says who it is and opens on a tap', (tester) async {
    final handle = tester.ensureSemantics();
    var taps = 0;
    await _pump(tester, _agent(AgentStatus.blocked, leads: '23'), onTap: () => taps++);
    expect(find.bySemanticsLabel('codex-2, needs you, leads goal 23'), findsOneWidget);
    await tester.tap(find.byType(StripTile));
    expect(taps, 1);
    handle.dispose();
  });
}
