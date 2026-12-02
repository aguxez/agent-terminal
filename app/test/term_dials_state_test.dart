import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/state/goal_terms.dart';
import 'package:agent_terminal/state/term_dials.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a workspace that never sent starts as the design remembers', () {
    expect(rememberedDials(null), dialDefaults);
    final terms = dialDefaults.at(DateTime(2026, 12, 2));
    expect(terms, const GoalTerms(done: DoneMeans.pr, access: Access.branch, ask: AskWhen.rightAway));
  });

  test('a tap goes round every value of its key', () {
    var choice = dialDefaults;
    final seen = <String>[];
    for (var i = 0; i < 4; i++) {
      choice = turnDial(choice, TermGroup.done);
      seen.add(dialOption(choice, TermGroup.done).short);
    }
    expect(seen, ['draft only', 'report back', 'merge when green', 'PR for review']);
    expect(dialOption(turnDial(dialDefaults, TermGroup.access), TermGroup.access).short, 'full access');
  });

  test('a check-back brings when a hard line asks, and no rush asks right away', () {
    final soon = turnDial(dialDefaults, TermGroup.back);
    expect(soon.backMinutes, 30);
    expect(dialLists(soon, TermGroup.back), [TermGroup.back, TermGroup.ask]);
    expect(dialLists(dialDefaults, TermGroup.back), [TermGroup.back]);
    final then = pickDial(soon, TermGroup.ask, 'atBack');
    expect((then.backMinutes, then.ask), (30, AskWhen.atBack));
    expect(pickDial(then, TermGroup.back, '').ask, AskWhen.rightAway);
    final later = pickDial(dialDefaults, TermGroup.back, '120');
    expect((later.backMinutes, later.ask), (120, AskWhen.rightAway));
  });

  test('a key is marked when it differs from what was last sent', () {
    expect(dialChanged(dialDefaults, dialDefaults, TermGroup.done), isFalse);
    expect(dialChanged(turnDial(dialDefaults, TermGroup.done), dialDefaults, TermGroup.done), isTrue);
    final sent = pickDial(dialDefaults, TermGroup.back, '30');
    final then = pickDial(sent, TermGroup.ask, 'atBack');
    expect(dialChanged(then, sent, TermGroup.back), isTrue);
    expect(dialChanged(then, sent, TermGroup.done), isFalse);
  });

  test("the sentence's one hour becomes the sooner check-back", () {
    expect(rememberedDials(const TermsChoice()).backMinutes, 30);
    expect(rememberedDials(const TermsChoice(backMinutes: 120)).backMinutes, 120);
    expect(rememberedDials(const TermsChoice(backMinutes: null)).backMinutes, isNull);
  });
}
