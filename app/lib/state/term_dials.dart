/// The three dials on the workspace's box (decision CL): their words, what a
/// tap and a pick do, and the caption. The values and what goes to the host
/// are [TermsChoice]'s.
library;

import '../proto/messages.dart';
import 'goal_terms.dart';

/// The keys on the box's lower edge, in order.
const dialGroups = [TermGroup.done, TermGroup.access, TermGroup.back];

/// One value of a dial: the list's phrase and the key's short form.
typedef DialOption = ({String value, String phrase, String short});

const _doneOptions = <DialOption>[
  (value: 'merge', phrase: "merge it once it's green", short: 'merge when green'),
  (value: 'pr', phrase: 'open a PR for me to review', short: 'PR for review'),
  (value: 'draft', phrase: 'leave it as a draft', short: 'draft only'),
  (value: 'report', phrase: 'just report back', short: 'report back'),
];

const _accessOptions = <DialOption>[
  (value: 'ask', phrase: 'ask before each command', short: 'ask each time'),
  (value: 'branch', phrase: 'stay on the branch', short: 'on the branch'),
  (value: 'full', phrase: 'go full, short of the hard lines', short: 'full access'),
];

const _backOptions = <DialOption>[
  (value: '', phrase: 'no rush', short: 'no rush'),
  (value: '30', phrase: "I'll look in 30 minutes", short: 'in 30 min'),
  (value: '120', phrase: "I'll look in 2 hours", short: 'in 2 h'),
];

const _askOptions = <DialOption>[
  (value: 'atBack', phrase: 'when I check back', short: 'ask me then'),
  (value: 'rightAway', phrase: 'right away', short: 'ask right away'),
];

List<DialOption> dialOptions(TermGroup group) => switch (group) {
      TermGroup.done => _doneOptions,
      TermGroup.access => _accessOptions,
      TermGroup.back => _backOptions,
      TermGroup.ask => _askOptions,
    };

/// The word on the key.
String dialKey(TermGroup group) => switch (group) {
      TermGroup.done => 'done',
      TermGroup.access => 'access',
      TermGroup.back => 'check back',
      TermGroup.ask => 'asks',
    };

/// The heading over a group's list.
String dialTitle(TermGroup group) => switch (group) {
      TermGroup.done => 'done means',
      TermGroup.access => 'access',
      TermGroup.back => 'check back',
      TermGroup.ask => 'a hard line asks',
    };

/// A workspace that has sent no goal yet.
const dialDefaults = TermsChoice(backMinutes: null, ask: AskWhen.rightAway);

/// What the dials start from in a workspace that last sent [stored]. A
/// check-back the dials have no value for (the sentence's one hour) becomes
/// the sooner one, so a goal is never looked at later than asked.
TermsChoice rememberedDials(TermsChoice? stored) {
  if (stored == null) return dialDefaults;
  final minutes = stored.backMinutes;
  if (minutes == null || _backOptions.any((option) => option.value == '$minutes')) return stored;
  return stored.copyWith(backMinutes: () => minutes < 120 ? 30 : 120);
}

DialOption dialOption(TermsChoice choice, TermGroup group) {
  final value = choice.valueOf(group);
  final options = dialOptions(group);
  return options.firstWhere((option) => option.value == value, orElse: () => options.first);
}

/// [choice] with [group] set to [value]. With no check-back, a hard line has
/// no later time to ask at.
TermsChoice pickDial(TermsChoice choice, TermGroup group, String value) {
  final next = choice.withValue(group, value);
  return group == TermGroup.back && next.backMinutes == null ? next.copyWith(ask: AskWhen.rightAway) : next;
}

/// [choice] after a tap on [group]'s key: its next value, round.
TermsChoice turnDial(TermsChoice choice, TermGroup group) {
  final options = dialOptions(group);
  final at = options.indexWhere((option) => option.value == choice.valueOf(group));
  return pickDial(choice, group, options[(at + 1) % options.length].value);
}

/// Whether [group]'s key differs from what the workspace last sent.
bool dialChanged(TermsChoice choice, TermsChoice remembered, TermGroup group) =>
    choice.valueOf(group) != remembered.valueOf(group) ||
    (group == TermGroup.back && choice.backMinutes != null && choice.ask != remembered.ask);

/// The groups a key's held list shows.
List<TermGroup> dialLists(TermsChoice choice, TermGroup group) => [
      group,
      if (group == TermGroup.back && choice.backMinutes != null) TermGroup.ask,
    ];
