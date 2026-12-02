/// A goal's terms as the person picks them (decision BX): the four phrases
/// of the sentence above the box, their choices in Open Design's words, and
/// what is remembered per workspace.
library;

import '../proto/messages.dart';

/// The four groups, in the sentence's order.
enum TermGroup { done, access, back, ask }

/// The check-back choices, minutes ahead; null is `no rush`.
const backChoices = <int?>[null, 30, 60, 120];

/// The lines no access crosses.
const hardLines = ['force-push', 'merge to main', 'delete data', 'production or secrets', 'spending money'];

/// What the person last picked for a workspace. The check-back is kept as how
/// far ahead it is, so a goal sent tomorrow is not due yesterday.
final class TermsChoice {
  const TermsChoice({
    this.done = DoneMeans.pr,
    this.access = Access.branch,
    this.backMinutes = 60,
    this.ask = AskWhen.atBack,
  });

  factory TermsChoice.fromJson(Map<String, Object?> m) {
    T pick<T extends Enum>(List<T> values, Object? raw, T fallback) =>
        values.where((value) => value.name == raw).firstOrNull ?? fallback;
    final back = m['back'];
    return TermsChoice(
      done: pick(DoneMeans.values, m['done'], DoneMeans.pr),
      access: pick(Access.values, m['access'], Access.branch),
      backMinutes: back is int && backChoices.contains(back) ? back : (m.containsKey('back') ? null : 60),
      ask: pick(AskWhen.values, m['ask'], AskWhen.atBack),
    );
  }

  final DoneMeans done;
  final Access access;
  final int? backMinutes;
  final AskWhen ask;

  TermsChoice copyWith({DoneMeans? done, Access? access, int? Function()? backMinutes, AskWhen? ask}) => TermsChoice(
        done: done ?? this.done,
        access: access ?? this.access,
        backMinutes: backMinutes == null ? this.backMinutes : backMinutes(),
        ask: ask ?? this.ask,
      );

  /// The terms a goal sent [now] carries.
  GoalTerms at(DateTime now) => GoalTerms(
        done: done,
        access: access,
        back: switch (backMinutes) {
          final minutes? => now.add(Duration(minutes: minutes)).millisecondsSinceEpoch ~/ 1000,
          null => null,
        },
        ask: ask,
      );

  /// The value [group] holds, as the host spells it.
  String valueOf(TermGroup group) => switch (group) {
        TermGroup.done => done.name,
        TermGroup.access => access.name,
        TermGroup.back => '${backMinutes ?? ''}',
        TermGroup.ask => ask.name,
      };

  /// [group] set to the option whose value is [value].
  TermsChoice withValue(TermGroup group, String value) => switch (group) {
        TermGroup.done => copyWith(done: DoneMeans.values.firstWhere((v) => v.name == value, orElse: () => done)),
        TermGroup.access => copyWith(access: Access.values.firstWhere((v) => v.name == value, orElse: () => access)),
        TermGroup.back => copyWith(backMinutes: () => int.tryParse(value)),
        TermGroup.ask => copyWith(ask: AskWhen.values.firstWhere((v) => v.name == value, orElse: () => ask)),
      };

  Map<String, Object?> toJson() => {'done': done.name, 'access': access.name, 'back': backMinutes, 'ask': ask.name};

  @override
  bool operator ==(Object other) =>
      other is TermsChoice &&
      other.done == done &&
      other.access == access &&
      other.backMinutes == backMinutes &&
      other.ask == ask;

  @override
  int get hashCode => Object.hash(done, access, backMinutes, ask);
}

/// `11:12`, the 24-hour clock the design writes.
String clockOf(DateTime at) => '${at.hour}:${at.minute.toString().padLeft(2, '0')}';

DateTime _fromUnix(int seconds) => DateTime.fromMillisecondsSinceEpoch(seconds * 1000);

/// The caption under a goal's message: the terms it was sent with, short.
String termsCaption(GoalTerms terms) {
  final back = switch (terms.back) {
    final back? => clockOf(_fromUnix(back)),
    null => null,
  };
  final done = switch (terms.done) {
    DoneMeans.merge => 'merge when green',
    DoneMeans.pr => 'PR for my review',
    DoneMeans.draft => 'draft only',
    DoneMeans.report => 'report back',
  };
  final access = switch (terms.access) {
    Access.ask => 'ask each command',
    Access.branch => 'on the branch',
    Access.full => 'full, hard lines',
  };
  final ask = switch (terms.ask) {
    AskWhen.rightAway => 'asks right away',
    AskWhen.atBack => back == null ? 'asks when stuck' : 'asks at $back',
  };
  return [done, access, back == null ? 'no rush' : 'back $back', ask].join(' · ');
}
