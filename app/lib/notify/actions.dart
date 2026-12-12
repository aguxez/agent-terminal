/// What a needs-you notification says and which buttons it carries, as pure
/// functions over a [PushNote]. The shade is drawn by Android, so everything
/// here is the little we supply: copy, ids, and the action list.
library;

import 'dart:convert';

import '../proto/json.dart';
import '../proto/messages.dart';

/// A channel per notify kind, named as Settings names them (flow step 9).
final class NotifyChannel {
  const NotifyChannel(this.id, this.name, this.description);

  final String id;
  final String name;
  final String description;
}

/// What Finished goals says, on its Android channel and its Settings row
/// (Open Design CT; the copy is one place so it can change).
const _doneName = 'Finished goals';
const _doneHelp = 'A goal its lead completed.';

const notifyChannels = <NotifyKind, NotifyChannel>{
  NotifyKind.approvals: NotifyChannel(
    'approvals',
    'Approvals',
    'An agent is asking to run something.',
  ),
  NotifyKind.questions: NotifyChannel(
    'questions',
    'Questions',
    'An agent is waiting for an answer.',
  ),
  NotifyKind.secrets: NotifyChannel(
    'secrets',
    'Passwords and codes',
    'An agent needs a password or a code. Never entered from the shade.',
  ),
  NotifyKind.failed: NotifyChannel(
    'failed',
    'Failed turns',
    'A turn stopped with an error, or a goal failed.',
  ),
  NotifyKind.holds: NotifyChannel(
    'holds',
    'Channel holds',
    'Reply or resume a task an agent holds for you.',
  ),
  NotifyKind.done: NotifyChannel('done', _doneName, _doneHelp),
};

/// The one row Settings draws per kind (Open Design `app/settings.html`,
/// `KINDS`): the channel's own name, and what the switch does to it.
({String name, String help}) settingsCopyFor(NotifyKind kind) => switch (kind) {
      NotifyKind.approvals => (
          name: notifyChannels[NotifyKind.approvals]!.name,
          help: '',
        ),
      NotifyKind.questions => (
          name: notifyChannels[NotifyKind.questions]!.name,
          help: '',
        ),
      NotifyKind.secrets => (
          name: notifyChannels[NotifyKind.secrets]!.name,
          help: 'You type it in the app.',
        ),
      NotifyKind.failed => (
          name: notifyChannels[NotifyKind.failed]!.name,
          help: 'An agent or a goal failed.',
        ),
      NotifyKind.holds => (
          name: notifyChannels[NotifyKind.holds]!.name,
          help: 'Tasks an agent holds for you.',
        ),
      NotifyKind.done => (name: _doneName, help: _doneHelp),
    };

/// The order Settings lists the kinds in (goal #1488's redraw): Channel holds
/// after Questions.
const settingsKindOrder = [
  NotifyKind.approvals,
  NotifyKind.questions,
  NotifyKind.holds,
  NotifyKind.secrets,
  NotifyKind.failed,
  NotifyKind.done,
];

/// The summary's own id, clear of every pane id.
const groupSummaryId = 1073741824;

/// The group key one host and session's notifications share: a phone paired
/// with several sees one group (iOS: thread) for each.
String groupKeyFor(String host, String session) => 'agents:$host:$session';

/// The group's name in the shade's header: the rail's words, `devbox [ pi ]`.
String groupNameFor(String host, String session) => '$host [ $session ]';

/// Longest option label that fits an Android action button; longer ones only
/// read as a truncation there, so they go behind Choose… instead.
const maxOptionChars = 20;

/// Android shows at most three action buttons. Two option buttons leave room
/// for Choose…; three fill the row, and a tap still opens the sheet.
const maxOptionButtons = 2;

NotifyKind kindOf(PushNote note) => switch (note) {
      AskedNote(:final question) => switch (question.kind) {
          ApproveQuestion() => NotifyKind.approvals,
          SecretQuestion() => NotifyKind.secrets,
          ChooseQuestion() || TextQuestion() || UnreadableQuestion() => NotifyKind.questions,
        },
      FailedNote() || GoalFailedNote() => NotifyKind.failed,
      ResolvedNote() => NotifyKind.questions,
      HeldNote() || HoldLiftedNote() => NotifyKind.holds,
      GoalDoneNote() => NotifyKind.done,
    };

/// What a hold's note stands for in the id space: one per task, apart from
/// every pane (`<channel>#<task>`, as the host's send log names it).
String holdSubject(String channel, String task) => '$channel#$task';

/// What a failed goal's note stands for: its own, apart from the goal's hold.
/// A goal that fails while on hold sends the lift and the failure, and push
/// services deliver them in any order, so the lift must never clear the failure.
String goalFailedSubject(String channel, String goal) => 'failed:$channel#$goal';

/// What a done goal's note stands for, apart from its hold and its failure.
String goalDoneSubject(String channel, String goal) => 'done:$channel#$goal';

/// A stable, positive notification id from a pane, so the same agent replaces
/// its own notification and nothing else. The host and session are in it
/// because a phone paired with several hosts sees the same pane ids on each.
/// Kept under 2^27: the plugin asks Android for a request code of `id * 16`,
/// which overflows an int32 above that.
int notificationIdFor(String pane, {required String host, required String session}) {
  var hash = 0x811c9dc5;
  for (final byte in utf8.encode('$host\u0000$session\u0000$pane')) {
    hash = (hash ^ byte) * 0x01000193 & 0xffffffff;
  }
  return hash & 0x07ffffff;
}

/// What a button does. `answer` buttons reach the host from a background
/// isolate; `open` buttons only bring the app up (which Android gates behind
/// the lock screen).
enum NotifyVerb { allow, deny, pick, reply, choose, typeIt, open, resume }

/// The id a shade hands back for one button: the verb's name, and the option
/// index for [NotifyVerb.pick]. One codec, so building and reading agree.
final class NotifyActionId {
  const NotifyActionId(this.verb, {this.option = 0});

  /// The button an id names, or null when it names none this build knows.
  static NotifyActionId? parse(String? id) {
    if (id == null) return null;
    final colon = id.indexOf(':');
    final name = colon < 0 ? id : id.substring(0, colon);
    for (final verb in NotifyVerb.values) {
      if (verb.name != name) continue;
      if (colon < 0) return NotifyActionId(verb);
      final option = int.tryParse(id.substring(colon + 1));
      if (verb != NotifyVerb.pick || option == null || option < 0) return null;
      return NotifyActionId(verb, option: option);
    }
    return null;
  }

  final NotifyVerb verb;

  /// The 0-based option index for [NotifyVerb.pick].
  final int option;

  String get id => verb == NotifyVerb.pick ? '${verb.name}:$option' : verb.name;
}

final class NotifyAction {
  const NotifyAction({
    required this.label,
    required this.verb,
    this.option = 0,
    this.collectText = false,
    this.opensApp = false,
  });

  /// What Android hands back when the button is tapped.
  String get id => NotifyActionId(verb, option: option).id;
  final String label;
  final NotifyVerb verb;

  /// The 0-based option index for [NotifyVerb.pick].
  final int option;

  /// True when the OS collects an inline reply for this button.
  final bool collectText;
  final bool opensApp;

  bool get answers => !opensApp && verb != NotifyVerb.open;
}

/// Everything needed to draw one notification, and to answer from it.
final class NotificationPlan {
  const NotificationPlan({
    required this.id,
    required this.kind,
    required this.channel,
    required this.title,
    required this.subtitle,
    required this.body,
    required this.bigText,
    required this.payload,
    required this.actions,
    this.tile,
    this.groupKey,
    this.groupName,
  });

  final int id;
  final NotifyKind kind;
  final NotifyChannel channel;
  final String title;

  /// `<agent> · <place>`, the shade's second line.
  final String subtitle;
  final String body;

  /// The body plus an approval's command, shown when the shade expands it.
  final String bigText;

  /// What the background isolate needs to open or answer it.
  final String payload;
  final List<NotifyAction> actions;

  /// The harness whose needs-you tile is the large icon; null draws none.
  final String? tile;
  final String? groupKey;

  /// `devbox [ pi ]`: the shade's header names the host and session.
  final String? groupName;
}

/// What a posted notification carries for the app to open or answer it: the
/// pane, the episode its buttons answer, and the little the shade cannot say.
final class NotifyPayload {
  const NotifyPayload({
    required this.pane,
    required this.kind,
    required this.title,
    this.episode,
    this.harness,
    this.agent,
    this.host,
    this.session,
    this.options = const [],
    this.subtitle,
    this.channel,
    this.task,
  });

  factory NotifyPayload.fromJson(Map<String, Object?> m) => NotifyPayload(
        pane: jsonStr(m, 'pane'),
        kind: NotifyKind.fromJson(m['kind']),
        title: jsonStr(m, 'title'),
        episode: jsonOptInt(m, 'episode'),
        harness: jsonOptStr(m, 'harness'),
        agent: jsonOptStr(m, 'agent'),
        host: jsonOptStr(m, 'host'),
        session: jsonOptStr(m, 'session'),
        options: switch (m['options']) {
          final List<Object?> list => list.whereType<String>().toList(growable: false),
          _ => const <String>[],
        },
        subtitle: jsonOptStr(m, 'subtitle'),
        channel: jsonOptStr(m, 'channel'),
        task: jsonOptStr(m, 'task'),
      );

  /// The payload in [json], or null when it is not one of ours.
  static NotifyPayload? tryDecode(String? json) {
    if (json == null || json.isEmpty) return null;
    try {
      return NotifyPayload.fromJson(jsonObject(json));
    } on Object {
      return null;
    }
  }

  final String pane;
  final NotifyKind kind;
  final String title;

  /// The episode the buttons answer; a failed turn never answers, so it has none.
  final int? episode;
  final String? harness;
  final String? agent;
  final String? host;

  /// The herdr session the pane is in, so a tap opens that one and an answer
  /// is sent to it.
  final String? session;

  /// The question's options, so a pick says which one and a note can be posted again.
  final List<String> options;

  /// `<agent> · <place>`, kept when the note is rewritten (`Sent "Allow".`).
  final String? subtitle;

  /// The channel and task of a hold, which a Reply posts to and a tap opens.
  final String? channel;
  final String? task;

  NotifyChannel get notifyChannel => notifyChannels[kind]!;

  /// The group this host and session's notes share, so the shade folds them together.
  String? get groupKey {
    final (host, session) = (this.host, this.session);
    return host == null ? null : groupKeyFor(host, session ?? '');
  }

  String? get groupName {
    final (host, session) = (this.host, this.session);
    return host == null || session == null ? null : groupNameFor(host, session);
  }

  /// What a hold's button does: Reply with its words, or Resume; null for
  /// anything else, or a Reply with nothing typed.
  HoldAction? holdActionFor(String? actionId, String? input) {
    final (channel, task) = (this.channel, this.task);
    if (kind != NotifyKind.holds || channel == null || task == null) return null;
    return switch (NotifyActionId.parse(actionId)?.verb) {
      NotifyVerb.resume => HoldAction(channel: channel, task: task),
      NotifyVerb.reply when input != null && input.trim().isNotEmpty =>
        HoldAction(channel: channel, task: task, reply: input.trim()),
      _ => null,
    };
  }

  /// The [Answer] a button stands for, or null when it only opens the app.
  ///
  /// A password's note never answers: its value is never typed into the shade,
  /// whatever button a notification carrying one pretends to have.
  Answer? answerFor(String? actionId, String? input) {
    if (kind == NotifyKind.secrets || episode == null) return null;
    final action = NotifyActionId.parse(actionId);
    if (action == null) return null;
    return switch (action.verb) {
      NotifyVerb.allow => const AllowAnswer(),
      NotifyVerb.deny => const DenyAnswer(),
      NotifyVerb.reply => input == null || input.trim().isEmpty ? null : ReplyAnswer(input),
      NotifyVerb.pick => action.option < options.length ? PickAnswer(action.option) : null,
      NotifyVerb.choose || NotifyVerb.typeIt || NotifyVerb.open || NotifyVerb.resume => null,
    };
  }

  Map<String, Object?> toJson() => {
        'pane': pane,
        'kind': kind.name,
        'title': title,
        'episode': ?episode,
        'harness': ?harness,
        'agent': ?agent,
        'host': ?host,
        'session': ?session,
        if (options.isNotEmpty) 'options': options,
        'subtitle': ?subtitle,
        'channel': ?channel,
        'task': ?task,
      };

  String encode() => jsonEncode(toJson());
}

/// A hold answered from the shade: [reply] posts to the task's thread and
/// lifts the hold; without it the hold is lifted with no words.
final class HoldAction {
  const HoldAction({required this.channel, required this.task, this.reply});

  final String channel;
  final String task;
  final String? reply;
}

/// Which buttons a note gets. Without Answer while locked the answer buttons
/// are absent from the shade: Android's action PendingIntents cannot be made
/// to ask for the device credential through this plugin, so the notification
/// is posted with only what opens the app — and opening it requires unlocking.
List<NotifyAction> actionsFor(Question question, {required bool answerWhileLocked}) =>
    switch (question.kind) {
      ApproveQuestion() => answerWhileLocked
          ? const [
              NotifyAction(label: 'Deny', verb: NotifyVerb.deny),
              NotifyAction(label: 'Allow', verb: NotifyVerb.allow),
            ]
          : const [],
      ChooseQuestion(:final options) => _chooseActions(options, answerWhileLocked),
      TextQuestion() => answerWhileLocked
          ? const [
              NotifyAction(label: 'Reply', verb: NotifyVerb.reply, collectText: true),
            ]
          : const [],
      SecretQuestion() => const [
          NotifyAction(label: 'Type it', verb: NotifyVerb.typeIt, opensApp: true),
        ],
      UnreadableQuestion() => const [],
    };

List<NotifyAction> _chooseActions(List<String> options, bool answerWhileLocked) {
  const choose = NotifyAction(label: 'Choose…', verb: NotifyVerb.choose, opensApp: true);
  if (!answerWhileLocked) return const [choose];
  final short = options.isNotEmpty && options.every((o) => o.trim().length <= maxOptionChars);
  if (!short) return const [choose];
  NotifyAction pick(int i) =>
      NotifyAction(label: options[i].trim(), verb: NotifyVerb.pick, option: i);
  // Three buttons is Android's cap: two options leave room for Choose… (OD
  // frame 3); a third short option fills the row instead, and a tap still
  // opens the sheet, so Choose… would only duplicate that.
  if (options.length > maxOptionButtons + 1) return const [choose];
  if (options.length == maxOptionButtons + 1) {
    return [for (var i = 0; i <= maxOptionButtons; i++) pick(i)];
  }
  return [for (var i = 0; i < options.length; i++) pick(i), choose];
}

/// The notification for an agent waiting on you.
NotificationPlan planForAsked(AskedNote note, {required bool answerWhileLocked}) {
  final harness = note.harness.name;
  final question = note.question;
  final kind = kindOf(note);
  final title = _titleFor(note);
  final approval = question.kind;
  final command = approval is ApproveQuestion ? approval.command : null;
  final subtitle = '${note.agent} · ${note.place}';
  final body = '$subtitle\n${_bodyFor(question)}';
  return NotificationPlan(
    id: notificationIdFor(question.pane, host: note.host, session: note.session),
    kind: kind,
    channel: notifyChannels[kind]!,
    title: title,
    subtitle: subtitle,
    body: body,
    bigText: command == null || command.isEmpty || _squash(body).contains(_squash(command)) ? body : '$body\n$command',
    payload: NotifyPayload(
      pane: question.pane,
      episode: question.episode,
      harness: harness,
      agent: note.agent,
      host: note.host,
      session: note.session,
      kind: kind,
      title: title,
      options: switch (question.kind) {
        ChooseQuestion(:final options) => options,
        _ => const <String>[],
      },
      subtitle: subtitle,
    ).encode(),
    actions: actionsFor(question, answerWhileLocked: answerWhileLocked),
    tile: harness,
    groupKey: groupKeyFor(note.host, note.session),
    groupName: groupNameFor(note.host, note.session),
  );
}

/// A turn that stopped with an error; it never answers, so a tap opens the app.
NotificationPlan planForFailed(FailedNote note) {
  final title = '${note.harness.name} stopped with an error';
  final subtitle = '${note.agent} · ${note.place}';
  final text = '$subtitle\n${note.text ?? 'The turn stopped with an error.'}';
  return NotificationPlan(
    id: notificationIdFor(note.pane, host: note.host, session: note.session),
    kind: NotifyKind.failed,
    channel: notifyChannels[NotifyKind.failed]!,
    title: title,
    subtitle: subtitle,
    body: text,
    bigText: text,
    payload: NotifyPayload(
      pane: note.pane,
      kind: NotifyKind.failed,
      title: title,
      harness: note.harness.name,
      agent: note.agent,
      host: note.host,
      session: note.session,
      subtitle: subtitle,
    ).encode(),
    actions: const [],
    groupKey: groupKeyFor(note.host, note.session),
    groupName: groupNameFor(note.host, note.session),
  );
}

/// A task (or goal) an agent holds for you: Resume and Reply, Android's inline
/// reply posting to the task's thread (OD `notifications.html?os=android-review`,
/// R1/R2). Without Answer while locked only a tap opens the app on it.
NotificationPlan planForHeld(HeldNote note, {required bool answerWhileLocked}) {
  final harness = note.harness.name;
  final title = '${_spoken(note.harness)} needs you';
  final subtitle = '${note.agent} · ${note.place}';
  final body = '$subtitle\n${note.text}';
  return NotificationPlan(
    id: notificationIdFor(holdSubject(note.channel, note.task), host: note.host, session: note.session),
    kind: NotifyKind.holds,
    channel: notifyChannels[NotifyKind.holds]!,
    title: title,
    subtitle: subtitle,
    body: body,
    bigText: body,
    payload: NotifyPayload(
      pane: holdSubject(note.channel, note.task),
      kind: NotifyKind.holds,
      title: title,
      harness: harness,
      agent: note.agent,
      host: note.host,
      session: note.session,
      subtitle: subtitle,
      channel: note.channel,
      task: note.task,
    ).encode(),
    actions: answerWhileLocked
        ? const [
            NotifyAction(label: 'Resume', verb: NotifyVerb.resume),
            NotifyAction(label: 'Reply', verb: NotifyVerb.reply, collectText: true),
          ]
        : const [],
    tile: harness,
    groupKey: groupKeyFor(note.host, note.session),
    groupName: groupNameFor(note.host, note.session),
  );
}

/// A goal that failed (R2): `#30 failed`, its lead and place, the board's reason.
NotificationPlan planForGoalFailed(GoalFailedNote note) => _planForGoal(
      note,
      kind: NotifyKind.failed,
      subject: goalFailedSubject(note.channel, note.goal),
      title: '#${note.goal} failed',
      channel: note.channel,
      goal: note.goal,
      agent: note.agent,
      place: note.place,
      line: note.reason,
    );

/// A goal its lead completed (CT): `#31 done`, its lead and place, the result.
NotificationPlan planForGoalDone(GoalDoneNote note) => _planForGoal(
      note,
      kind: NotifyKind.done,
      subject: goalDoneSubject(note.channel, note.goal),
      title: '#${note.goal} done',
      channel: note.channel,
      goal: note.goal,
      agent: note.agent,
      place: note.place,
      line: note.result,
    );

/// A note about a whole goal: no buttons, no tile, and a tap opens the goal.
NotificationPlan _planForGoal(
  PushNote note, {
  required NotifyKind kind,
  required String subject,
  required String title,
  required String channel,
  required String goal,
  required String? agent,
  required String place,
  required String? line,
}) {
  final subtitle = agent == null ? place : '$agent · $place';
  final body = line == null || line.isEmpty ? subtitle : '$subtitle\n$line';
  return NotificationPlan(
    id: notificationIdFor(subject, host: note.host, session: note.session),
    kind: kind,
    channel: notifyChannels[kind]!,
    title: title,
    subtitle: subtitle,
    body: body,
    bigText: body,
    payload: NotifyPayload(
      pane: subject,
      kind: kind,
      title: title,
      agent: agent,
      host: note.host,
      session: note.session,
      subtitle: subtitle,
      channel: channel,
      task: goal,
    ).encode(),
    actions: const [],
    groupKey: groupKeyFor(note.host, note.session),
    groupName: groupNameFor(note.host, note.session),
  );
}

NotificationPlan? planFor(PushNote note, {required bool answerWhileLocked}) => switch (note) {
      AskedNote() => planForAsked(note, answerWhileLocked: answerWhileLocked),
      FailedNote() => planForFailed(note),
      HeldNote() => planForHeld(note, answerWhileLocked: answerWhileLocked),
      GoalFailedNote() => planForGoalFailed(note),
      GoalDoneNote() => planForGoalDone(note),
      ResolvedNote() || HoldLiftedNote() => null,
    };

final _leadingYour = RegExp(r'^your\s+', caseSensitive: false);
final _leadingVowel = RegExp('^[aeiou]', caseSensitive: false);
final _spaces = RegExp(r'\s+');

/// A harness as a title says it: Antigravity's wire name is `agy`, but the
/// shade reads `antigravity needs you` (R4).
String _spoken(Harness harness) => harness is AntigravityHarness ? 'antigravity' : harness.name;

/// `<harness> needs you`, or the secret's own need (`hermes needs a sudo
/// password`), the harness's "your" read as "a".
String _titleFor(AskedNote note) {
  final harness = _spoken(note.harness);
  final kind = note.question.kind;
  if (kind is! SecretQuestion) return '$harness needs you';
  final need = kind.need.trim();
  final yours = _leadingYour.firstMatch(need);
  if (yours == null) return need.isEmpty ? '$harness needs you' : '$harness needs $need';
  // The harness says "your sudo password"; the shade speaks about it: "a sudo password".
  final what = need.substring(yours.end);
  if (what.isEmpty) return '$harness needs you';
  return '$harness needs ${_leadingVowel.hasMatch(what) ? 'an' : 'a'} $what';
}

/// Hermes writes the command into its question's text, so the expanded shade
/// adds the command only when the body does not already show it.
String _squash(String text) => text.replaceAll(_spaces, ' ').trim();

String _bodyFor(Question question) => switch (question.kind) {
      ApproveQuestion() => question.text.isEmpty ? 'Allow this command?' : question.text,
      SecretQuestion(:final lines) =>
        question.text.isNotEmpty ? question.text : (lines.isEmpty ? 'Needs a password.' : lines.first),
      UnreadableQuestion() => "Its question couldn't be read. Open it to see the pane.",
      _ => question.text,
    };

/// The summary over one host's notifications: `2 agents need you`. It rides the
/// newest child's channel, so it never lands in a channel of its own.
final class GroupSummary {
  const GroupSummary({
    required this.count,
    required this.title,
    required this.subtitle,
    required this.groupKey,
    required this.channel,
    this.groupName,
  });

  final int count;
  final String title;
  final String subtitle;
  final String groupKey;
  final NotifyChannel channel;

  /// `devbox [ pi ]`, the header over the group.
  final String? groupName;
}

/// The summary to post for [plans], in posting order (oldest first), or null
/// when the newest note is the only one of its host's group.
GroupSummary? summaryFor(List<NotificationPlan> plans) {
  if (plans.isEmpty) return null;
  final newest = plans.last;
  final groupKey = newest.groupKey;
  if (groupKey == null) return null;
  final sharing = [
    for (final plan in plans)
      if (plan.groupKey == groupKey) plan,
  ];
  if (sharing.length < 2) return null;
  return GroupSummary(
    count: sharing.length,
    title: '${sharing.length} agents need you',
    subtitle: sharing.map((p) => p.subtitle.split(' · ').first).join(' · '),
    groupKey: groupKey,
    channel: sharing.last.channel,
    groupName: newest.groupName,
  );
}
