import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/screens/receiver_line.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/frame.dart';

void main() {
  test("each box's line is the design's, word for word", () {
    expect(const NewGoalReceiver('nails', hasLead: true).words, 'new goal for nails · a lead plans it and starts the agents');
    expect(const NewGoalReceiver('datfit', hasLead: false).words, 'new goal for datfit · starts a lead to plan it');
    expect(const GoalReplyReceiver(goal: '23', lead: 'hermes-7').words, 'reply to #23 · hermes-7 leads it');
    expect(
      const AgentReceiver('codex-2', told: (lead: 'hermes-7', goal: '23')).words,
      "to codex-2 · hermes-7, #23's lead, is told",
    );
    expect(const AgentReceiver('codex-2').words, 'to codex-2');
  });

  testWidgets('the receiver is set in ink in a muted line', (tester) async {
    await tester.pumpWidget(frame(const ReceiverLine(GoalReplyReceiver(goal: '23', lead: 'hermes-7'))));
    final text = tester.widget<Text>(find.byType(Text));
    expect(text.style?.color, AtColors.mu);
    final runs = (text.textSpan! as TextSpan).children!.cast<TextSpan>();
    expect(runs.map((run) => (run.text, run.style?.color)), [
      ('reply to ', null),
      ('#23', AtColors.ink),
      (' · hermes-7 leads it', null),
    ]);
  });
}
