/// A goal's terms as the person picks them (decision BX): the four phrases
/// of the sentence above the box, their choices in Open Design's words, and
/// what is remembered per workspace.
library;

import '../proto/messages.dart';

/// The four groups, in the sentence's order.
enum TermGroup { done, access, back, ask }

/// One choice of a group: what the sentence says, the caption's short form
/// and the card's line under it.
final class TermOption {
  const TermOption(this.value, this.phrase, this.short, this.detail);

  final String value;
  final String phrase;
  final String short;
  final String detail;
}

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

  /// The value [group] holds, as its option's [TermOption.value].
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

/// The card's title for [group].
String termTitle(TermGroup group) => switch (group) {
      TermGroup.done => 'done means',
      TermGroup.access => 'access · the agents ask only past it',
      TermGroup.back => 'check back',
      TermGroup.ask => 'when a hard line asks',
    };

/// The options of [group], their words reading the check-back off [back] (a
/// clock time, or null for no rush) and [now].
List<TermOption> termOptions(TermGroup group, {required DateTime now, required String? back}) => switch (group) {
      TermGroup.done => const [
          TermOption('merge', "merge it once it's green", 'merge when green', 'the PR merges when checks pass'),
          TermOption('pr', 'open a PR for me to review', 'PR for my review', 'nothing merges until you do'),
          TermOption('draft', 'leave it as a draft', 'draft only', 'a draft PR, for you to pick up'),
          TermOption('report', 'just report back', 'report back', "no PR: what it found, and what it would do"),
        ],
      TermGroup.access => const [
          TermOption('ask', 'ask before each command', 'ask each command', 'every command asks first, as today'),
          TermOption('branch', 'stay on the branch', 'on the branch',
              'anything it can undo: commands, packages, files, its own branch'),
          TermOption('full', 'go full, short of the hard lines', 'full, hard lines', "everything except what can't be undone"),
        ],
      TermGroup.back => [
          for (final minutes in backChoices)
            switch (minutes) {
              null => const TermOption('', 'no rush', 'no rush', "it tells you only when it's done"),
              final minutes => TermOption(
                  '$minutes',
                  "I'll look at ${clockOf(now.add(Duration(minutes: minutes)))}",
                  'back ${clockOf(now.add(Duration(minutes: minutes)))}',
                  minutes < 60 ? 'in $minutes min' : 'in ${minutes ~/ 60} h',
                ),
            },
        ],
      TermGroup.ask => [
          TermOption(
            'atBack',
            back == null ? "and ask me only when it's stuck" : 'and ask me at $back',
            back == null ? 'asks when stuck' : 'asks at $back',
            back == null
                ? 'it asks once every task is blocked'
                : 'the other tasks keep going; it asks sooner only if everything is blocked',
          ),
          const TermOption('rightAway', 'and ask me right away', 'asks right away',
              'the question comes the moment a hard line is reached'),
        ],
    };

/// The option [choice] holds in [group].
TermOption termOption(TermsChoice choice, TermGroup group, DateTime now) {
  final back = switch (choice.backMinutes) {
    final minutes? => clockOf(now.add(Duration(minutes: minutes))),
    null => null,
  };
  final options = termOptions(group, now: now, back: back);
  final value = choice.valueOf(group);
  return options.firstWhere((option) => option.value == value, orElse: () => options.first);
}

/// The lines that always stop for [access]: with `stay on the branch`, also
/// anything off its branch; `ask` asks before everything.
List<String> hardLinesFor(Access access) =>
    access == Access.branch ? ['anything off its branch', ...hardLines] : hardLines;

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
