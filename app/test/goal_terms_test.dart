import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/state/goal_terms.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime(2026, 11, 26, 10, 12);

  group('the terms as words', () {
    test('the check-back is sent as a time, remembered as how far ahead', () {
      final choice = const TermsChoice().withValue(TermGroup.back, '30');
      final terms = choice.at(now);
      expect(terms.back, now.add(const Duration(minutes: 30)).millisecondsSinceEpoch ~/ 1000);
      expect(TermsChoice.fromJson(choice.toJson()), choice);
      final noRush = const TermsChoice().withValue(TermGroup.back, '');
      expect(noRush.at(now).back, isNull);
      expect(TermsChoice.fromJson(noRush.toJson()).backMinutes, isNull);
      expect(TermsChoice.fromJson(const {}), const TermsChoice(), reason: 'nothing kept is the default');
    });

    test('the caption is the short words, the time as a clock', () {
      final terms = const TermsChoice().at(now);
      expect(termsCaption(terms), 'PR for my review · on the branch · back 11:12 · asks at 11:12');
      expect(termsCaption(const GoalTerms(done: DoneMeans.merge, access: Access.full, ask: AskWhen.rightAway)),
          'merge when green · full, hard lines · no rush · asks right away');
    });

    test('each workspace remembers its own', () {
      const report = TermsChoice(done: DoneMeans.report);
      final settings = const Settings().copyWith(goalTerms: {'nails': report});
      final read = Settings.fromJson(settings.toJson());
      expect(read.goalTerms['nails'], report);
      expect(read.goalTerms['acme'], isNull);
    });
  });
}
