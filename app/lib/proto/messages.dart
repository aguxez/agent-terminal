/// Dart mirror of `crates/proto` (at-proto). Every shape the Rust side emits
/// decodes here and encodes back to the same JSON; the fixtures in
/// `fixtures/proto/messages.jsonl` are the test of that.
library;

import 'json.dart';

enum AgentStatus {
  idle,
  working,
  blocked,
  done;

  static AgentStatus fromJson(String raw) => switch (raw) {
        'idle' => AgentStatus.idle,
        'working' => AgentStatus.working,
        'blocked' => AgentStatus.blocked,
        'done' => AgentStatus.done,
        _ => throw FormatException('unknown agent status: $raw'),
      };

  String get json => name;

  /// UI word per the design system: needs you, working, finished, resting.
  String get word => switch (this) {
        AgentStatus.blocked => 'needs you',
        AgentStatus.working => 'working',
        AgentStatus.done => 'finished',
        AgentStatus.idle => 'resting',
      };
}

/// The harnesses an adapter exists for; anything else keeps herdr's name.
sealed class Harness {
  const Harness();

  /// A name this build does not know yet reads as that harness without an
  /// adapter, so a newer host never breaks the fleet.
  factory Harness.fromJson(Map<String, Object?> m) => switch (jsonStr(m, 'name')) {
        'hermes' => const HermesHarness(),
        'claude' => const ClaudeHarness(),
        'codex' => const CodexHarness(),
        'agy' => const AntigravityHarness(),
        'other' => OtherHarness(jsonStr(m, 'raw')),
        final name => OtherHarness(name),
      };

  /// The name used for the icon and the breadcrumb (`claude`, `codex`, …).
  String get name;

  Map<String, Object?> toJson();
}

final class HermesHarness extends Harness {
  const HermesHarness();

  @override
  String get name => 'hermes';

  @override
  Map<String, Object?> toJson() => {'name': 'hermes'};
}

final class ClaudeHarness extends Harness {
  const ClaudeHarness();

  @override
  String get name => 'claude';

  @override
  Map<String, Object?> toJson() => {'name': 'claude'};
}

final class CodexHarness extends Harness {
  const CodexHarness();

  @override
  String get name => 'codex';

  @override
  Map<String, Object?> toJson() => {'name': 'codex'};
}

final class AntigravityHarness extends Harness {
  const AntigravityHarness();

  @override
  String get name => 'agy';

  @override
  Map<String, Object?> toJson() => {'name': 'agy'};
}

final class OtherHarness extends Harness {
  const OtherHarness(this.raw);

  final String raw;

  @override
  String get name => raw;

  @override
  Map<String, Object?> toJson() => {'name': 'other', 'raw': raw};
}

sealed class PaneKind {
  const PaneKind();

  factory PaneKind.fromJson(Map<String, Object?> m) => switch (jsonStr(m, 'kind')) {
        'shell' => const ShellKind(),
        'agent' => AgentKind(
            harness: Harness.fromJson(jsonMap(m, 'harness')),
            status: AgentStatus.fromJson(jsonStr(m, 'status')),
            completionSeq: jsonInt(m, 'completion_seq'),
            stateChangeSeq: jsonInt(m, 'state_change_seq'),
          ),
        final other => throw FormatException('unknown pane kind: $other'),
      };

  Map<String, Object?> toJson();
}

final class ShellKind extends PaneKind {
  const ShellKind();

  @override
  Map<String, Object?> toJson() => {'kind': 'shell'};
}

final class AgentKind extends PaneKind {
  const AgentKind({
    required this.harness,
    required this.status,
    required this.completionSeq,
    required this.stateChangeSeq,
  });

  final Harness harness;
  final AgentStatus status;

  /// herdr's completion_seq: the done check clears once the app reports it opened.
  final int completionSeq;

  /// herdr's state_change_seq; while blocked it names the question's episode.
  final int stateChangeSeq;

  @override
  Map<String, Object?> toJson() => {
        'kind': 'agent',
        'harness': harness.toJson(),
        'status': status.json,
        'completion_seq': completionSeq,
        'state_change_seq': stateChangeSeq,
      };
}

final class GridSize {
  const GridSize({required this.cols, required this.rows});

  factory GridSize.fromJson(Map<String, Object?> m) =>
      GridSize(cols: jsonInt(m, 'cols'), rows: jsonInt(m, 'rows'));

  final int cols;
  final int rows;

  Map<String, Object?> toJson() => {'cols': cols, 'rows': rows};
}

/// An agent's place in its workspace's channel (decision BG). Null on a pane
/// the host does not bind to a board.
final class Member {
  const Member({this.lead = false, this.workerOf, this.hold, this.goal, this.tells});

  factory Member.fromJson(Map<String, Object?> m) => Member(
        lead: m['lead'] == true,
        workerOf: jsonOptStr(m, 'worker_of'),
        hold: jsonOptStr(m, 'hold'),
        goal: jsonOptStr(m, 'goal'),
        tells: jsonOptStr(m, 'tells'),
      );

  /// The channel's lead: the agent the person started there, not one the host
  /// started for it.
  final bool lead;

  /// A worker the host started under this pane's id for a ready task.
  final String? workerOf;

  /// The task this agent put on hold for the person.
  final String? hold;

  /// The open goal the agent works on: the one it leads, else the one whose
  /// task it holds, else the one it was started for.
  final String? goal;

  /// The lead of [goal] who is told of a message sent to this agent
  /// (decision CN): set while the agent holds a task of that goal and does not
  /// lead it.
  final String? tells;

  Map<String, Object?> toJson() => {
        if (lead) 'lead': true,
        'worker_of': ?workerOf,
        'hold': ?hold,
        'goal': ?goal,
        'tells': ?tells,
      };
}

/// What the workspace menu's Channel row says.
final class ChannelSummary {
  const ChannelSummary({required this.id, required this.onHold, required this.inPlay, this.goals = const []});

  factory ChannelSummary.fromJson(Map<String, Object?> m) => ChannelSummary(
        id: jsonStr(m, 'id'),
        onHold: jsonInt(m, 'on_hold'),
        inPlay: jsonInt(m, 'in_play'),
        goals: jsonOptObjectList(m, 'goals').map(GoalSummary.fromJson).toList(growable: false),
      );

  final String id;

  /// Tasks on hold for the person.
  final int onHold;

  /// Tasks not finished: waiting, ready, working or on hold.
  final int inPlay;

  /// The channel's open goals, oldest first, so Home draws the workspace's row
  /// without reading its log. Workspaces sharing a channel carry the same ones.
  final List<GoalSummary> goals;

  Map<String, Object?> toJson() => {
        'id': id,
        'on_hold': onHold,
        'in_play': inPlay,
        if (goals.isNotEmpty) 'goals': [for (final goal in goals) goal.toJson()],
      };
}

/// An open goal as Home draws it (decisions CH, CI). [title] and a question's
/// text carry mentions as a channel entry's text does (`@[<pane id>]`).
final class GoalSummary {
  const GoalSummary({
    required this.id,
    required this.title,
    required this.state,
    this.lead,
    required this.done,
    required this.tasks,
    this.questions = const [],
  });

  factory GoalSummary.fromJson(Map<String, Object?> m) => GoalSummary(
        id: jsonStr(m, 'id'),
        title: jsonStr(m, 'title'),
        state: TaskState.fromJson(jsonStr(m, 'state')),
        lead: jsonOptMap(m, 'lead') == null ? null : Author.fromJson(jsonMap(m, 'lead')),
        done: jsonInt(m, 'done'),
        tasks: jsonInt(m, 'tasks'),
        questions: jsonOptObjectList(m, 'questions').map(GoalQuestion.fromJson).toList(growable: false),
      );

  /// The board's number, without the `#`.
  final String id;

  /// The goal's first line.
  final String title;
  final TaskState state;

  /// Its lead while it has one.
  final Author? lead;

  /// Its tasks that are done.
  final int done;

  /// Its tasks, whatever their state.
  final int tasks;

  /// The questions that wait for the person, oldest first.
  final List<GoalQuestion> questions;

  Map<String, Object?> toJson() => {
        'id': id,
        'title': title,
        'state': state.json,
        'lead': ?lead?.toJson(),
        'done': done,
        'tasks': tasks,
        if (questions.isNotEmpty) 'questions': [for (final question in questions) question.toJson()],
      };
}

/// One task of a goal held on a question for the person.
final class GoalQuestion {
  const GoalQuestion({required this.task, required this.by, required this.text, this.at});

  factory GoalQuestion.fromJson(Map<String, Object?> m) => GoalQuestion(
        task: jsonStr(m, 'task'),
        by: Author.fromJson(jsonMap(m, 'by')),
        text: jsonStr(m, 'text'),
        at: jsonOptInt(m, 'at'),
      );

  /// The task on hold: the goal itself when its lead asks.
  final String task;

  /// Who asked.
  final Author by;

  /// The question's first line.
  final String text;

  /// When it was asked, unix seconds; null when the host cannot say.
  final int? at;

  Map<String, Object?> toJson() => {'task': task, 'by': by.toJson(), 'text': text, 'at': ?at};
}

final class Pane {
  const Pane({
    required this.id,
    required this.tab,
    required this.kind,
    required this.title,
    required this.size,
    required this.seen,
    this.subagents = 0,
    this.member,
  });

  factory Pane.fromJson(Map<String, Object?> m) => Pane(
        id: jsonStr(m, 'id'),
        tab: jsonInt(m, 'tab'),
        kind: PaneKind.fromJson(jsonMap(m, 'kind')),
        title: jsonStr(m, 'title'),
        size: jsonOptMap(m, 'size') == null ? null : GridSize.fromJson(jsonMap(m, 'size')),
        seen: jsonBool(m, 'seen'),
        subagents: jsonOptInt(m, 'subagents') ?? 0,
        member: jsonOptMap(m, 'member') == null ? null : Member.fromJson(jsonMap(m, 'member')),
      );

  final String id;

  /// 1-based tab position inside its workspace.
  final int tab;
  final PaneKind kind;

  /// Task title with herdr's status glyphs stripped; may be empty.
  final String title;
  final GridSize? size;
  final bool seen;

  /// Subagents the agent runs; they can outlive its own turn.
  final int subagents;

  /// A task this agent put on hold for the person: needs you, whatever the
  /// agent's own screen says (decision BG).
  final Member? member;

  AgentKind? get agent => kind is AgentKind ? kind as AgentKind : null;

  AgentStatus? get status => agent?.status;

  /// The status the screens draw: an agent whose subagents still run is not
  /// finished or resting yet, though its own turn ended. Stop and the working
  /// bar keep reading [status], since only the agent's own turn can be stopped.
  /// A hold on the board reads as needs you: the task waits on the person.
  AgentStatus? get shown => switch (status) {
        null => null,
        _ when member?.hold != null => AgentStatus.blocked,
        AgentStatus.done || AgentStatus.idle when subagents > 0 => AgentStatus.working,
        final other => other,
      };

  /// The task this agent holds for the person, when it does.
  String? get heldTask => member?.hold;

  /// The task title as the app shows it; herdr leaves it empty until a task exists.
  String get displayTitle => title.trim().isEmpty ? 'No task title yet' : title.trim();

  Pane copyWith({PaneKind? kind, bool? seen}) => Pane(
        id: id,
        tab: tab,
        kind: kind ?? this.kind,
        title: title,
        size: size,
        seen: seen ?? this.seen,
        subagents: subagents,
        member: member,
      );

  Map<String, Object?> toJson() => {
        'id': id,
        'tab': tab,
        'kind': kind.toJson(),
        'title': title,
        'size': size?.toJson(),
        'seen': seen,
        if (subagents > 0) 'subagents': subagents,
        if (member case final member?) 'member': member.toJson(),
      };
}

final class Workspace {
  const Workspace({
    required this.id,
    required this.label,
    required this.repo,
    required this.linkedWorktree,
    required this.path,
    required this.panes,
    this.channel,
  });

  factory Workspace.fromJson(Map<String, Object?> m) => Workspace(
        id: jsonStr(m, 'id'),
        label: jsonStr(m, 'label'),
        repo: jsonOptStr(m, 'repo'),
        linkedWorktree: jsonBool(m, 'linked_worktree'),
        // Hosts before the workspace menu sent no folder: the menu shows none.
        path: jsonOptStr(m, 'path'),
        panes: jsonObjectList(m, 'panes').map(Pane.fromJson).toList(growable: false),
        channel: jsonOptMap(m, 'channel') == null
            ? null
            : ChannelSummary.fromJson(jsonMap(m, 'channel')),
      );

  final String id;
  final String label;

  /// herdr's worktree.repo_key; workspaces sharing it are one project.
  final String? repo;
  final bool linkedWorktree;

  /// Absolute folder new tabs start in: the checkout, else the first pane's cwd.
  final String? path;
  final List<Pane> panes;

  /// The workspace's channel, when the host runs a board (decision BG).
  final ChannelSummary? channel;

  Workspace copyWith({List<Pane>? panes}) => Workspace(
        id: id,
        label: label,
        repo: repo,
        linkedWorktree: linkedWorktree,
        path: path,
        panes: panes ?? this.panes,
        channel: channel,
      );

  Map<String, Object?> toJson() => {
        'id': id,
        'label': label,
        'repo': repo,
        'linked_worktree': linkedWorktree,
        'path': path,
        'panes': panes.map((p) => p.toJson()).toList(growable: false),
        if (channel case final channel?) 'channel': channel.toJson(),
      };
}

/// An agent the host can start in a workspace, as the workspace menu lists it.
/// The harness's own status bar while a turn runs, as the host's adapter read it.
final class Busy {
  const Busy({this.verb, this.elapsed, this.extras = const []});

  factory Busy.fromJson(Map<String, Object?> m) => Busy(
        verb: jsonOptStr(m, 'verb'),
        elapsed: jsonOptInt(m, 'elapsed'),
        extras: jsonStrList(m, 'extras'),
      );

  /// The harness's word (`contemplating…`); null when its bar shows none.
  final String? verb;

  /// Seconds into the turn when the bar was read; null when it shows no clock.
  final int? elapsed;

  /// Model, context and the like, in the bar's order.
  final List<String> extras;

  Map<String, Object?> toJson() => {'verb': verb, 'elapsed': elapsed, 'extras': extras};
}

/// One subagent a harness shows while it runs.
final class Subagent {
  const Subagent({required this.goal, this.elapsed, this.activity});

  factory Subagent.fromJson(Map<String, Object?> m) => Subagent(
        goal: jsonStr(m, 'goal'),
        elapsed: jsonOptInt(m, 'elapsed'),
        activity: jsonOptStr(m, 'activity'),
      );

  /// The task it was given, as the harness clipped it.
  final String goal;
  final int? elapsed;

  /// What it is doing now (its last tool or note).
  final String? activity;

  Map<String, Object?> toJson() => {'goal': goal, 'elapsed': elapsed, 'activity': activity};
}

/// A pane's subagents. `live` counts them even when the harness collapsed
/// its list and `shown` is empty.
final class Subagents {
  const Subagents({required this.live, required this.shown});

  factory Subagents.fromJson(Map<String, Object?> m) => Subagents(
        live: jsonInt(m, 'live'),
        shown: jsonObjectList(m, 'shown').map(Subagent.fromJson).toList(growable: false),
      );

  final int live;
  final List<Subagent> shown;

  Map<String, Object?> toJson() => {'live': live, 'shown': shown.map((s) => s.toJson()).toList(growable: false)};
}

/// A shell command the agent started in the background and left running.
final class BackgroundProcess {
  const BackgroundProcess({required this.command, this.elapsed, this.activity});

  factory BackgroundProcess.fromJson(Map<String, Object?> m) => BackgroundProcess(
        command: jsonStr(m, 'command'),
        elapsed: jsonOptInt(m, 'elapsed'),
        activity: jsonOptStr(m, 'activity'),
      );

  final String command;
  final int? elapsed;

  /// Its last line of output, when the harness keeps one.
  final String? activity;

  Map<String, Object?> toJson() => {'command': command, 'elapsed': elapsed, 'activity': activity};
}

/// A pane's background processes. `live` counts them even when the harness
/// names fewer than run.
final class Processes {
  const Processes({required this.live, required this.shown});

  factory Processes.fromJson(Map<String, Object?> m) => Processes(
        live: jsonInt(m, 'live'),
        shown: jsonObjectList(m, 'shown').map(BackgroundProcess.fromJson).toList(growable: false),
      );

  static const none = Processes(live: 0, shown: []);

  final int live;
  final List<BackgroundProcess> shown;

  Map<String, Object?> toJson() => {'live': live, 'shown': shown.map((p) => p.toJson()).toList(growable: false)};
}

final class Launcher {
  const Launcher({required this.kind, required this.args});

  factory Launcher.fromJson(Map<String, Object?> m) => Launcher(
        kind: jsonStr(m, 'kind'),
        args: jsonStrList(m, 'args'),
      );

  /// herdr's agent kind; also the executable.
  final String kind;
  final List<String> args;

  String get name => kind == 'agy' ? 'antigravity' : kind;

  /// The command as the menu prints it: `hermes --tui`.
  String get command => [kind, ...args].join(' ');

  Map<String, Object?> toJson() => {'kind': kind, 'args': args};
}

enum SlashKind { command, skill }

/// One entry of the slash list above the composer.
final class SlashCommand {
  const SlashCommand({required this.name, required this.description, required this.kind});

  factory SlashCommand.fromJson(Map<String, Object?> m) => SlashCommand(
        name: jsonStr(m, 'name'),
        description: jsonStr(m, 'description'),
        kind: switch (jsonStr(m, 'kind')) {
          'command' => SlashKind.command,
          'skill' => SlashKind.skill,
          final other => throw FormatException('unknown slash kind: $other'),
        },
      );

  /// Without the leading `/`.
  final String name;
  final String description;
  final SlashKind kind;

  Map<String, Object?> toJson() => {'name': name, 'description': description, 'kind': kind.name};
}

final class Fleet {
  const Fleet({required this.revision, required this.workspaces});

  factory Fleet.fromJson(Map<String, Object?> m) => Fleet(
        revision: jsonInt(m, 'revision'),
        workspaces:
            jsonObjectList(m, 'workspaces').map(Workspace.fromJson).toList(growable: false),
      );

  final int revision;
  final List<Workspace> workspaces;

  Map<String, Object?> toJson() => {
        'revision': revision,
        'workspaces': workspaces.map((w) => w.toJson()).toList(growable: false),
      };
}

sealed class QuestionKind {
  const QuestionKind();

  factory QuestionKind.fromJson(Map<String, Object?> m) => switch (jsonStr(m, 'kind')) {
        'approve' => ApproveQuestion(
            jsonOptStr(m, 'command'),
            more: m['more'] == null ? const [] : jsonStrList(m, 'more'),
          ),
        'choose' => ChooseQuestion(jsonStrList(m, 'options')),
        'text' => const TextQuestion(),
        'secret' => SecretQuestion(need: jsonStr(m, 'need'), lines: jsonStrList(m, 'lines')),
        'unreadable' => UnreadableQuestion(jsonStrList(m, 'tail')),
        final other => throw FormatException('unknown question kind: $other'),
      };

  Map<String, Object?> toJson();
}

final class ApproveQuestion extends QuestionKind {
  const ApproveQuestion(this.command, {this.more = const []});

  final String? command;

  /// The harness's other ways to allow (Hermes: `Allow this session`,
  /// `Always allow`), answered with a [PickAnswer] into this list; Allow
  /// always means once (decision AM).
  final List<String> more;

  @override
  Map<String, Object?> toJson() => {'kind': 'approve', 'command': command, if (more.isNotEmpty) 'more': more};
}

final class ChooseQuestion extends QuestionKind {
  const ChooseQuestion(this.options);

  final List<String> options;

  @override
  Map<String, Object?> toJson() => {'kind': 'choose', 'options': options};
}

final class TextQuestion extends QuestionKind {
  const TextQuestion();

  @override
  Map<String, Object?> toJson() => {'kind': 'text'};
}

/// A password, secret or code the harness masks as it is typed. Answered
/// with a [ReplyAnswer] the app never shows or keeps.
final class SecretQuestion extends QuestionKind {
  const SecretQuestion({required this.need, required this.lines});

  /// What it asks for, as a title says it: `your sudo password`.
  final String need;

  /// The harness's own prompt lines.
  final List<String> lines;

  @override
  Map<String, Object?> toJson() => {'kind': 'secret', 'need': need, 'lines': lines};
}

final class UnreadableQuestion extends QuestionKind {
  const UnreadableQuestion(this.tail);

  final List<String> tail;

  @override
  Map<String, Object?> toJson() => {'kind': 'unreadable', 'tail': tail};
}

final class Question {
  const Question({
    required this.pane,
    required this.episode,
    required this.text,
    required this.kind,
  });

  factory Question.fromJson(Map<String, Object?> m) => Question(
        pane: jsonStr(m, 'pane'),
        episode: jsonInt(m, 'episode'),
        text: jsonStr(m, 'text'),
        kind: QuestionKind.fromJson(jsonMap(m, 'kind')),
      );

  final String pane;

  /// herdr's state_change_seq when the agent turned blocked.
  final int episode;
  final String text;
  final QuestionKind kind;

  Map<String, Object?> toJson() => {
        'pane': pane,
        'episode': episode,
        'text': text,
        'kind': kind.toJson(),
      };
}

sealed class Answer {
  const Answer();

  Map<String, Object?> toJson();
}

final class AllowAnswer extends Answer {
  const AllowAnswer();

  @override
  Map<String, Object?> toJson() => {'kind': 'allow'};
}

final class DenyAnswer extends Answer {
  const DenyAnswer();

  @override
  Map<String, Object?> toJson() => {'kind': 'deny'};
}

final class PickAnswer extends Answer {
  const PickAnswer(this.index);

  /// 0-based index into [ChooseQuestion.options].
  final int index;

  @override
  Map<String, Object?> toJson() => {'kind': 'pick', 'value': index};
}

final class ReplyAnswer extends Answer {
  const ReplyAnswer(this.text);

  final String text;

  @override
  Map<String, Object?> toJson() => {'kind': 'reply', 'value': text};
}

/// Who wrote something in a channel (decision BG).
sealed class Author {
  const Author();

  factory Author.fromJson(Map<String, Object?> m) => switch (jsonStr(m, 'kind')) {
        'you' => const YouAuthor(),
        'agent' => AgentAuthor(
            pane: jsonOptStr(m, 'pane'),
            profile: jsonStr(m, 'profile'),
          ),
        'someone' => SomeoneAuthor(jsonStr(m, 'handle')),
        final other => throw FormatException('unknown author: $other'),
      };

  Map<String, Object?> toJson();
}

/// The person, from this phone or any other client of the board.
final class YouAuthor extends Author {
  const YouAuthor();

  @override
  Map<String, Object?> toJson() => {'kind': 'you'};
}

/// A bound agent. [pane] is null once its terminal is gone; [profile] is its
/// board name, for an agent the fleet no longer holds.
final class AgentAuthor extends Author {
  const AgentAuthor({required this.pane, required this.profile});

  final String? pane;
  final String profile;

  @override
  Map<String, Object?> toJson() =>
      {'kind': 'agent', 'pane': ?pane, 'profile': profile};
}

/// Anyone else the board knows, by its handle.
final class SomeoneAuthor extends Author {
  const SomeoneAuthor(this.handle);

  final String handle;

  @override
  Map<String, Object?> toJson() => {'kind': 'someone', 'handle': handle};
}

/// A task's place on the board, as the app draws it (decision BG).
enum TaskState {
  waiting,
  ready,
  working,
  blocked,
  done,
  failed,
  canceled;

  static TaskState fromJson(String raw) => switch (raw) {
        'waiting' => TaskState.waiting,
        'ready' => TaskState.ready,
        'working' => TaskState.working,
        'blocked' => TaskState.blocked,
        'done' => TaskState.done,
        'failed' => TaskState.failed,
        'canceled' => TaskState.canceled,
        _ => throw FormatException('unknown task state: $raw'),
      };

  String get json => name;

  /// Still to be done or being done; done, failed and canceled are closed.
  bool get open => switch (this) {
        TaskState.waiting || TaskState.ready || TaskState.working || TaskState.blocked => true,
        TaskState.done || TaskState.failed || TaskState.canceled => false,
      };
}

/// A task's hold: the question its holder asked the person.
final class Hold {
  const Hold({required this.by, required this.text, this.answered = false, this.at});

  factory Hold.fromJson(Map<String, Object?> m) => Hold(
        by: Author.fromJson(jsonMap(m, 'by')),
        text: jsonStr(m, 'text'),
        answered: m['answered'] == true,
        at: jsonOptInt(m, 'at'),
      );

  final Author by;
  final String text;

  /// The hold was lifted; the question stays, without its buttons.
  final bool answered;

  /// When it was asked, unix seconds; null when the host cannot say.
  final int? at;

  Map<String, Object?> toJson() =>
      {'by': by.toJson(), 'text': text, if (answered) 'answered': true, 'at': ?at};
}

/// One entry of a channel's log, in the board's order (decision BG).
sealed class ChannelEntry {
  const ChannelEntry();

  factory ChannelEntry.fromJson(Map<String, Object?> m) => switch (jsonStr(m, 'kind')) {
        'message' => ChannelMessage(
            id: jsonStr(m, 'id'),
            by: Author.fromJson(jsonMap(m, 'by')),
            at: jsonInt(m, 'at'),
            text: jsonStr(m, 'text'),
            thread: jsonOptStr(m, 'thread'),
            media: jsonOptObjectList(m, 'media').map(Media.fromJson).toList(growable: false),
          ),
        'task' => ChannelTask(
            id: jsonStr(m, 'id'),
            by: Author.fromJson(jsonMap(m, 'by')),
            at: jsonInt(m, 'at'),
            title: jsonStr(m, 'title'),
            detail: jsonOptStr(m, 'detail') ?? '',
            state: TaskState.fromJson(jsonStr(m, 'state')),
            holder: jsonOptMap(m, 'holder') == null
                ? null
                : Author.fromJson(jsonMap(m, 'holder')),
            needs: jsonOptStrList(m, 'needs'),
            hold: jsonOptMap(m, 'hold') == null ? null : Hold.fromJson(jsonMap(m, 'hold')),
            result: jsonOptStr(m, 'result'),
            finishedAt: jsonOptInt(m, 'finished_at'),
            goal: jsonOptStr(m, 'goal'),
          ),
        'goal' => ChannelGoal.fromJson(m),
        'host' => ChannelHost(
            at: jsonInt(m, 'at'),
            did: HostDid.fromJson(jsonMap(m, 'did')),
          ),
        final other => throw FormatException('unknown channel entry: $other'),
      };

  /// A page of the log. An entry of a kind this build does not know, or of a
  /// known kind that does not decode, becomes a [ChannelUnknown] that draws
  /// nothing, so one bad line costs itself and not the whole log, and the
  /// host's `from` still indexes the page.
  static List<ChannelEntry> listFromJson(List<Map<String, Object?>> entries) => [
        for (final m in entries) _entryOrUnknown(m),
      ];

  static ChannelEntry _entryOrUnknown(Map<String, Object?> m) {
    try {
      final entry = ChannelEntry.fromJson(m);
      return _timesDrawable(entry) ? entry : ChannelUnknown(m);
    } on FormatException {
      return ChannelUnknown(m);
    }
  }

  /// A time past what a `DateTime` holds would throw where the log draws it.
  static bool _timesDrawable(ChannelEntry entry) {
    final finished = switch (entry) {
      ChannelTask(:final finishedAt) || ChannelGoal(:final finishedAt) => finishedAt,
      _ => null,
    };
    bool drawable(int seconds) => seconds.abs() <= _maxSeconds;
    return drawable(entry.at) && (finished == null || drawable(finished));
  }

  /// `DateTime`'s range in seconds, 8.64e15 ms.
  static const _maxSeconds = 8640000000000;

  /// Unix seconds, where the entry sits in the log.
  int get at;

  Map<String, Object?> toJson();
}

/// A message. [thread] is the root it replies in, null at the top level. In
/// [text] a mention of a member the fleet holds is `@[<pane id>]`, which the
/// app draws as the member's name; any other mention is `@<name>`.
final class ChannelMessage extends ChannelEntry {
  const ChannelMessage({
    required this.id,
    required this.by,
    required this.at,
    required this.text,
    this.thread,
    this.media = const [],
  });

  final String id;
  final Author by;

  @override
  final int at;
  final String text;
  final String? thread;
  final List<Media> media;

  @override
  Map<String, Object?> toJson() => {
        'kind': 'message',
        'id': id,
        'by': by.toJson(),
        'at': at,
        'text': text,
        'thread': ?thread,
        if (media.isNotEmpty) 'media': [for (final m in media) m.toJson()],
      };
}

/// A task, where it was posted. Its line changes in place as it moves.
final class ChannelTask extends ChannelEntry {
  const ChannelTask({
    required this.id,
    required this.by,
    required this.at,
    required this.title,
    this.detail = '',
    required this.state,
    this.holder,
    this.needs = const [],
    this.hold,
    this.result,
    this.finishedAt,
    this.goal,
  });

  /// The board's number, without the `#`.
  final String id;
  final Author by;

  @override
  final int at;

  /// The task's first line.
  final String title;

  /// The rest of its text: the thread's one sentence of detail.
  final String detail;
  final TaskState state;

  /// Who holds it while working or on hold.
  final Author? holder;

  /// The tasks it waits on.
  final List<String> needs;
  final Hold? hold;

  /// The holder's one line on what it did, once done or failed.
  final String? result;

  /// When it was last done, failed or canceled, for the log's time order.
  final int? finishedAt;

  /// The goal it belongs to (decision BO): it sits inline in that goal's
  /// thread, not in the channel's own log.
  final String? goal;

  bool get isFinished =>
      state == TaskState.done || state == TaskState.failed || state == TaskState.canceled;

  @override
  Map<String, Object?> toJson() => {
        'kind': 'task',
        'id': id,
        'by': by.toJson(),
        'at': at,
        'title': title,
        if (detail.isNotEmpty) 'detail': detail,
        'state': state.json,
        if (holder case final holder?) 'holder': holder.toJson(),
        if (needs.isNotEmpty) 'needs': needs,
        if (hold case final hold?) 'hold': hold.toJson(),
        'result': ?result,
        'finished_at': ?finishedAt,
        'goal': ?goal,
      };
}

/// A goal (decision BO): the person's top-level message, which the host made
/// a task with a lead of its own. The app draws the message, then the goal's
/// line under it; a tap opens its thread (messages whose `thread` is [id],
/// tasks whose `goal` is [id]).
final class ChannelGoal extends ChannelEntry {
  const ChannelGoal({
    required this.id,
    required this.by,
    required this.at,
    required this.text,
    this.media = const [],
    required this.state,
    this.lead,
    required this.tasks,
    this.waiting,
    this.hold,
    this.result,
    this.closed,
    this.finishedAt,
    this.terms,
    this.readback,
    this.stalled = false,
    this.hardline,
    this.receipt,
  });

  factory ChannelGoal.fromJson(Map<String, Object?> m) => ChannelGoal(
        id: jsonStr(m, 'id'),
        by: Author.fromJson(jsonMap(m, 'by')),
        at: jsonInt(m, 'at'),
        text: jsonStr(m, 'text'),
        media: jsonOptObjectList(m, 'media').map(Media.fromJson).toList(growable: false),
        state: TaskState.fromJson(jsonStr(m, 'state')),
        lead: jsonOptMap(m, 'lead') == null ? null : Author.fromJson(jsonMap(m, 'lead')),
        tasks: jsonInt(m, 'tasks'),
        waiting: jsonOptInt(m, 'waiting'),
        hold: jsonOptMap(m, 'hold') == null ? null : Hold.fromJson(jsonMap(m, 'hold')),
        result: jsonOptStr(m, 'result'),
        closed: jsonOptMap(m, 'closed') == null ? null : GoalCloser.fromJson(jsonMap(m, 'closed')),
        finishedAt: jsonOptInt(m, 'finished_at'),
        terms: jsonOptMap(m, 'terms') == null ? null : GoalTerms.fromJson(jsonMap(m, 'terms')),
        readback: jsonOptMap(m, 'readback') == null ? null : ReadBack.fromJson(jsonMap(m, 'readback')),
        stalled: m['stalled'] == true,
        hardline: jsonOptMap(m, 'hardline') == null ? null : HardLineAsk.fromJson(jsonMap(m, 'hardline')),
        receipt: jsonOptMap(m, 'receipt') == null ? null : Receipt.fromJson(jsonMap(m, 'receipt')),
      );

  /// The board's number, without the `#`; also the id of the message that opened it.
  final String id;
  final Author by;

  @override
  final int at;
  final String text;
  final List<Media> media;

  /// [TaskState.waiting] means waiting for a free lead ([waiting] says how
  /// many goals run); [TaskState.blocked] means the goal or one of its tasks
  /// is on hold for the person.
  final TaskState state;

  /// Its lead while it has one.
  final Author? lead;

  /// The tasks of this goal, whatever their state.
  final int tasks;

  /// While waiting: the goals that run in the channel, the cap it waits behind.
  final int? waiting;
  final Hold? hold;

  /// The closer's one line, once done.
  final String? result;

  /// Who closed it, once done or canceled.
  final GoalCloser? closed;
  final int? finishedAt;

  /// What it was sent with (decision BX); null for a goal sent before terms.
  final GoalTerms? terms;

  /// The lead's saying the goal back (decision BX).
  final ReadBack? readback;

  /// Its lead went idle without finishing it (decision BY).
  final bool stalled;

  /// The goal's one hard-line question (decisions BX, BY), while a task of it
  /// is held on one.
  final HardLineAsk? hardline;

  /// Once done: what the host itself can vouch for (decision BY).
  final Receipt? receipt;

  bool get isFinished =>
      state == TaskState.done || state == TaskState.failed || state == TaskState.canceled;

  /// This goal as the phone draws it before the host says so; every field it
  /// is not given is kept.
  ChannelGoal copyWith({TaskState? state, Hold? hold, GoalCloser? closed, ReadBack? readback, bool? stalled}) => ChannelGoal(
        id: id,
        by: by,
        at: at,
        text: text,
        media: media,
        state: state ?? this.state,
        lead: lead,
        tasks: tasks,
        waiting: waiting,
        hold: hold ?? this.hold,
        result: result,
        closed: closed ?? this.closed,
        finishedAt: finishedAt,
        terms: terms,
        readback: readback ?? this.readback,
        stalled: stalled ?? this.stalled,
        hardline: hardline,
        receipt: receipt,
      );

  @override
  Map<String, Object?> toJson() => {
        'kind': 'goal',
        'id': id,
        'by': by.toJson(),
        'at': at,
        'text': text,
        if (media.isNotEmpty) 'media': [for (final m in media) m.toJson()],
        'state': state.json,
        if (lead case final lead?) 'lead': lead.toJson(),
        'tasks': tasks,
        'waiting': ?waiting,
        if (hold case final hold?) 'hold': hold.toJson(),
        'result': ?result,
        if (closed case final closed?) 'closed': closed.toJson(),
        'finished_at': ?finishedAt,
        if (terms case final terms?) 'terms': terms.toJson(),
        if (readback case final readback?) 'readback': readback.toJson(),
        if (stalled) 'stalled': true,
        if (hardline case final hardline?) 'hardline': hardline.toJson(),
        if (receipt case final receipt?) 'receipt': receipt.toJson(),
      };
}

/// A task held on a hard line (decision BX): the agent stopped at [kind] and
/// asks the person. While [parked] the host holds the question back until
/// the check-back time, [until], and the goal's other tasks carry on.
final class HardLineAsk {
  const HardLineAsk({required this.task, required this.kind, required this.words, this.parked = false, this.until, this.at = 0});

  factory HardLineAsk.fromJson(Map<String, Object?> m) => HardLineAsk(
        task: jsonStr(m, 'task'),
        kind: jsonStr(m, 'kind'),
        words: jsonStr(m, 'words'),
        parked: m['parked'] == true,
        until: jsonOptInt(m, 'until'),
        at: jsonOptInt(m, 'at') ?? 0,
      );

  final String task;

  /// `force-push`, `merge-to-main`, `delete-data`, `production-or-secrets`, `off-branch`.
  final String kind;

  /// The agent's own words, from its block.
  final String words;
  final bool parked;

  /// The check-back time, Unix seconds, while parked; null is no rush.
  final int? until;

  /// When the task was blocked, Unix seconds like [ChannelEntry.at]: the log
  /// draws the question there. 0 when the host cannot say, and it stands where
  /// it always did.
  final int at;

  Map<String, Object?> toJson() => {
        'task': task,
        'kind': kind,
        'words': words,
        if (parked) 'parked': true,
        'until': ?until,
        if (at != 0) 'at': at,
      };
}

/// What the person answers a hard-line question (decision BX).
enum HardLineAnswer {
  /// No: the task is unblocked with `denied: <the post's words>`.
  deny,

  /// Yes, once: a single-use grant for that line on that task.
  allowOnce,

  /// Yes, and for the rest of this goal.
  widen;

  static HardLineAnswer fromJson(String raw) => _named(values, raw, 'hard-line answer');
  String get json => _snake(name);
}

T _named<T extends Enum>(List<T> values, String raw, String what) => values.firstWhere(
      (value) => _snake(value.name) == raw,
      orElse: () => throw FormatException('unknown $what: $raw'),
    );

final _capital = RegExp('[A-Z]');

String _snake(String name) => name.replaceAllMapped(_capital, (m) => '_${m[0]!.toLowerCase()}');

/// What done means for a goal (decision BX).
enum DoneMeans {
  /// Merge it once it's green.
  merge,

  /// Open a PR for me to review.
  pr,

  /// Leave it as a draft.
  draft,

  /// Just report back.
  report;

  static DoneMeans fromJson(String raw) => _named(values, raw, 'done means');
  String get json => _snake(name);
}

/// How far a goal's agents go without asking (decision BX).
enum Access {
  /// Ask before each command.
  ask,

  /// Stay on the branch: anything it can undo.
  branch,

  /// Go full, short of the hard lines.
  full;

  static Access fromJson(String raw) => _named(values, raw, 'access');
  String get json => _snake(name);
}

/// When a hard line asks (decision BY).
enum AskWhen {
  /// At the check-back time (the default).
  atBack,
  rightAway;

  static AskWhen fromJson(String raw) => _named(values, raw, 'ask when');
  String get json => _snake(name);
}

/// The terms a goal is sent with (decision BX).
final class GoalTerms {
  const GoalTerms({required this.done, required this.access, this.back, this.ask = AskWhen.atBack});

  factory GoalTerms.fromJson(Map<String, Object?> m) => GoalTerms(
        done: DoneMeans.fromJson(jsonStr(m, 'done')),
        access: Access.fromJson(jsonStr(m, 'access')),
        back: jsonOptInt(m, 'back'),
        ask: AskWhen.fromJson(jsonStr(m, 'ask')),
      );

  final DoneMeans done;
  final Access access;

  /// The check-back time, unix seconds; null is `no rush`.
  final int? back;
  final AskWhen ask;

  Map<String, Object?> toJson() =>
      {'done': done.json, 'access': access.json, 'back': ?back, 'ask': ask.json};

  @override
  bool operator ==(Object other) =>
      other is GoalTerms && other.done == done && other.access == access && other.back == back && other.ask == ask;

  @override
  int get hashCode => Object.hash(done, access, back, ask);
}

/// The read-back (decision BX): the lead's reply [id] in the goal's thread,
/// and when the person said Looks right to it.
final class ReadBack {
  const ReadBack({required this.id, this.agreed});

  factory ReadBack.fromJson(Map<String, Object?> m) =>
      ReadBack(id: jsonStr(m, 'id'), agreed: jsonOptInt(m, 'agreed'));

  final String id;
  final int? agreed;

  Map<String, Object?> toJson() => {'id': id, 'agreed': ?agreed};
}

/// A finished goal's facts, as the host found them (decision BY). A check
/// the host could not find out is null, and the app leaves it out.
final class Receipt {
  const Receipt({this.pr, this.tests, this.diff, this.commit, this.past = const []});

  factory Receipt.fromJson(Map<String, Object?> m) => Receipt(
        pr: jsonOptMap(m, 'pr') == null ? null : PullRequest.fromJson(jsonMap(m, 'pr')),
        tests: jsonOptStr(m, 'tests') == null ? null : Checks.fromJson(jsonStr(m, 'tests')),
        diff: jsonOptMap(m, 'diff') == null ? null : DiffSize.fromJson(jsonMap(m, 'diff')),
        commit: jsonOptStr(m, 'commit'),
        past: jsonOptStrList(m, 'past'),
      );

  final PullRequest? pr;

  /// Whether the checks passed on the work's last commit.
  final Checks? tests;

  /// The size of the change against `main`.
  final DiffSize? diff;

  /// The commit the work landed as in `main`, once it did.
  final String? commit;

  /// The hard lines the goal went past, from the grants the host wrote and the
  /// agents used (never the lead's words): `force-push`, `delete-data`...
  final List<String> past;

  Map<String, Object?> toJson() => {
        if (pr case final pr?) 'pr': pr.toJson(),
        if (tests case final tests?) 'tests': tests.json,
        if (diff case final diff?) 'diff': diff.toJson(),
        'commit': ?commit,
        if (past.isNotEmpty) 'past': past,
      };
}

enum PullState {
  draft,
  open,
  merged,
  closed;

  static PullState fromJson(String raw) => _named(values, raw, 'pull state');
  String get json => _snake(name);
}

final class PullRequest {
  const PullRequest({required this.number, required this.url, required this.state});

  factory PullRequest.fromJson(Map<String, Object?> m) => PullRequest(
        number: jsonInt(m, 'number'),
        url: jsonStr(m, 'url'),
        state: PullState.fromJson(jsonStr(m, 'state')),
      );

  final int number;
  final String url;
  final PullState state;

  Map<String, Object?> toJson() => {'number': number, 'url': url, 'state': state.json};
}

enum Checks {
  passed,
  failed,

  /// The repo runs none.
  none;

  static Checks fromJson(String raw) => _named(values, raw, 'checks');
  String get json => _snake(name);
}

final class DiffSize {
  const DiffSize({required this.files, required this.added, required this.removed});

  factory DiffSize.fromJson(Map<String, Object?> m) =>
      DiffSize(files: jsonInt(m, 'files'), added: jsonInt(m, 'added'), removed: jsonInt(m, 'removed'));

  final int files;
  final int added;
  final int removed;

  Map<String, Object?> toJson() => {'files': files, 'added': added, 'removed': removed};
}

/// Who closed a goal (decision BO).
sealed class GoalCloser {
  const GoalCloser();

  factory GoalCloser.fromJson(Map<String, Object?> m) => switch (jsonStr(m, 'by')) {
        'lead' => GoalClosedByLead(jsonStr(m, 'name')),
        'you' => const GoalClosedByYou(),
        'itself' => GoalClosedItself(jsonStr(m, 'commit')),
        final other => throw FormatException('unknown goal closer: $other'),
      };

  Map<String, Object?> toJson();
}

/// Its lead. The lead ends with its goal, so [name] is what the strip called
/// it then (`hermes 03`).
final class GoalClosedByLead extends GoalCloser {
  const GoalClosedByLead(this.name);

  final String name;

  @override
  Map<String, Object?> toJson() => {'by': 'lead', 'name': name};
}

/// The person, from this phone or any other client: the goal reads `canceled`.
final class GoalClosedByYou extends GoalCloser {
  const GoalClosedByYou();

  @override
  Map<String, Object?> toJson() => {'by': 'you'};
}

/// The host, once every task of it was done and [commit] was in `main`.
final class GoalClosedItself extends GoalCloser {
  const GoalClosedItself(this.commit);

  final String commit;

  @override
  Map<String, Object?> toJson() => {'by': 'itself', 'commit': commit};
}

/// A role a channel starts agents for (decision BO).
enum AgentRole {
  lead,
  workers;

  static AgentRole fromJson(String raw) => switch (raw) {
        'lead' => AgentRole.lead,
        'workers' => AgentRole.workers,
        _ => throw FormatException('unknown agent role: $raw'),
      };

  String get json => name;
}

/// A model a harness runs: Hermes names a provider with it
/// (`anthropic · claude-opus-5-5`), the others the id alone.
final class HarnessModel {
  const HarnessModel({this.provider, required this.id});

  factory HarnessModel.fromJson(Map<String, Object?> m) =>
      HarnessModel(provider: jsonOptStr(m, 'provider'), id: jsonStr(m, 'id'));

  final String? provider;
  final String id;

  @override
  bool operator ==(Object other) => other is HarnessModel && other.provider == provider && other.id == id;

  @override
  int get hashCode => Object.hash(provider, id);

  Map<String, Object?> toJson() => {'provider': ?provider, 'id': id};
}

/// What one role of a channel starts on.
final class RoleChoice {
  const RoleChoice({required this.harness, this.model, this.effort});

  factory RoleChoice.fromJson(Map<String, Object?> m) => RoleChoice(
        harness: jsonStr(m, 'harness'),
        model: jsonOptMap(m, 'model') == null ? null : HarnessModel.fromJson(jsonMap(m, 'model')),
        effort: jsonOptStr(m, 'effort'),
      );

  /// A launcher's kind.
  final String harness;

  /// Null: the harness's own default model.
  final HarnessModel? model;

  /// Null: the harness's own default effort.
  final String? effort;

  @override
  bool operator ==(Object other) =>
      other is RoleChoice && other.harness == harness && other.model == model && other.effort == effort;

  @override
  int get hashCode => Object.hash(harness, model, effort);

  Map<String, Object?> toJson() => {
        'harness': harness,
        if (model case final model?) 'model': model.toJson(),
        'effort': ?effort,
      };
}

/// The reasoning efforts a harness offers beside its model (decision CE).
/// [levels] are the harness's levels for its default model and for any model
/// not named in [byModel].
final class Efforts {
  const Efforts({required this.levels, this.byModel = const []});

  factory Efforts.fromJson(Map<String, Object?> m) => Efforts(
        levels: jsonStrList(m, 'levels'),
        byModel: jsonOptObjectList(m, 'by_model').map(ModelEfforts.fromJson).toList(growable: false),
      );

  final List<String> levels;
  final List<ModelEfforts> byModel;

  /// The levels [model] (or the harness's default model when null) takes.
  List<String> levelsFor(HarnessModel? model) {
    if (model != null) {
      for (final entry in byModel) {
        if (entry.model == model) return entry.levels;
      }
    }
    return levels;
  }

  /// Whether [level] is an effort [model] (or the harness's default) takes.
  bool allows(HarnessModel? model, String level) => levelsFor(model).contains(level);

  Map<String, Object?> toJson() => {
        'levels': levels,
        if (byModel.isNotEmpty) 'by_model': [for (final entry in byModel) entry.toJson()],
      };
}

/// The efforts one model takes.
final class ModelEfforts {
  const ModelEfforts({required this.model, required this.levels});

  factory ModelEfforts.fromJson(Map<String, Object?> m) => ModelEfforts(
        model: HarnessModel.fromJson(jsonMap(m, 'model')),
        levels: jsonStrList(m, 'levels'),
      );

  final HarnessModel model;
  final List<String> levels;

  Map<String, Object?> toJson() => {'model': model.toJson(), 'levels': levels};
}

/// A role as the channel's settings show it: what the next goal starts on,
/// and whether the channel set it ([own]) or it is the host's default.
final class RoleSetting {
  const RoleSetting({required this.choice, this.own = false});

  factory RoleSetting.fromJson(Map<String, Object?> m) =>
      RoleSetting(choice: RoleChoice.fromJson(jsonMap(m, 'choice')), own: m['own'] == true);

  final RoleChoice choice;
  final bool own;

  Map<String, Object?> toJson() => {'choice': choice.toJson(), if (own) 'own': true};
}

/// An entry of a kind a later host sends and this build does not know: it
/// holds its place in the page and draws nothing.
final class ChannelUnknown extends ChannelEntry {
  const ChannelUnknown(this.raw);

  final Map<String, Object?> raw;

  @override
  int get at => jsonOptInt(raw, 'at') ?? 0;

  @override
  Map<String, Object?> toJson() => raw;
}

/// What the host did: the quiet mono lines.
final class ChannelHost extends ChannelEntry {
  const ChannelHost({required this.at, required this.did});

  @override
  final int at;
  final HostDid did;

  @override
  Map<String, Object?> toJson() => {'kind': 'host', 'at': at, 'did': did.toJson()};
}

sealed class HostDid {
  const HostDid();

  factory HostDid.fromJson(Map<String, Object?> m) => switch (jsonStr(m, 'kind')) {
        'started' => HostStarted(lead: jsonStr(m, 'lead'), workers: jsonStrList(m, 'workers')),
        'ended' => HostEnded(lead: jsonStr(m, 'lead'), worker: jsonStr(m, 'worker'), name: jsonStr(m, 'name')),
        'wrote' => HostWrote(
            goal: jsonStr(m, 'goal'),
            task: jsonStr(m, 'task'),
            worker: jsonStr(m, 'worker'),
            name: jsonStr(m, 'name'),
            words: jsonStr(m, 'words'),
          ),
        final other => throw FormatException('unknown host action: $other'),
      };

  Map<String, Object?> toJson();
}

/// The host started [workers] under [lead] for ready tasks.
final class HostStarted extends HostDid {
  const HostStarted({required this.lead, required this.workers});

  final String lead;
  final List<String> workers;

  @override
  Map<String, Object?> toJson() => {'kind': 'started', 'lead': lead, 'workers': workers};
}

/// The host ended [worker] once [lead]'s checkout had its work (decision BM).
/// Its pane is gone, so [name] is what the strip called it then.
final class HostEnded extends HostDid {
  const HostEnded({required this.lead, required this.worker, required this.name});

  final String lead;
  final String worker;
  final String name;

  @override
  Map<String, Object?> toJson() => {'kind': 'ended', 'lead': lead, 'worker': worker, 'name': name};
}

/// The person sent [words] straight to [worker] while it held [task] of [goal]
/// (decision CN). [name] is what the app called the worker then.
final class HostWrote extends HostDid {
  const HostWrote({required this.goal, required this.task, required this.worker, required this.name, required this.words});

  final String goal;
  final String task;
  final String worker;
  final String name;
  final String words;

  @override
  Map<String, Object?> toJson() =>
      {'kind': 'wrote', 'goal': goal, 'task': task, 'worker': worker, 'name': name, 'words': words};
}

/// Whether a goal's lead has heard of a message sent to its worker.
sealed class NoticeState {
  const NoticeState();

  factory NoticeState.fromJson(Map<String, Object?> m) => switch (jsonStr(m, 'kind')) {
        'telling' => const NoticeTelling(),
        'told' => const NoticeTold(),
        'failed' => NoticeFailed(jsonStr(m, 'reason')),
        final other => throw FormatException('unknown notice state: $other'),
      };

  Map<String, Object?> toJson();
}

/// Not yet: the lead is mid-turn, on a question, or not up.
final class NoticeTelling extends NoticeState {
  const NoticeTelling();

  @override
  Map<String, Object?> toJson() => {'kind': 'telling'};
}

final class NoticeTold extends NoticeState {
  const NoticeTold();

  @override
  Map<String, Object?> toJson() => {'kind': 'told'};
}

/// The host gave up; [TellLeadMsg] tries again.
final class NoticeFailed extends NoticeState {
  const NoticeFailed(this.reason);

  final String reason;

  @override
  Map<String, Object?> toJson() => {'kind': 'failed', 'reason': reason};
}

/// A message sent to a worker, as its goal's lead hears of it (decision CN).
final class LeadNotice {
  const LeadNotice({
    required this.id,
    required this.pane,
    required this.at,
    required this.text,
    required this.goal,
    required this.task,
    required this.state,
    this.lead,
    this.leadName,
  });

  factory LeadNotice.fromJson(Map<String, Object?> m) => LeadNotice(
        id: jsonStr(m, 'id'),
        pane: jsonStr(m, 'pane'),
        at: jsonInt(m, 'at'),
        text: jsonStr(m, 'text'),
        goal: jsonStr(m, 'goal'),
        task: jsonStr(m, 'task'),
        lead: jsonOptStr(m, 'lead'),
        leadName: jsonOptStr(m, 'lead_name'),
        state: NoticeState.fromJson(jsonMap(m, 'state')),
      );

  /// Names the notice across updates, and in [TellLeadMsg].
  final String id;

  /// The worker the message went to.
  final String pane;

  /// When the host sent the message on, unix seconds.
  final int at;

  /// The send's text.
  final String text;
  final String goal;
  final String task;

  /// The goal's lead; null while the goal has none running.
  final String? lead;

  /// What the app called [lead], kept because its pane may be gone.
  final String? leadName;
  final NoticeState state;

  Map<String, Object?> toJson() => {
        'id': id,
        'pane': pane,
        'at': at,
        'text': text,
        'goal': goal,
        'task': task,
        'lead': ?lead,
        'lead_name': ?leadName,
        'state': state.toJson(),
      };
}

sealed class Turn {
  const Turn();

  factory Turn.fromJson(Map<String, Object?> m) => switch (jsonStr(m, 'kind')) {
        'you' => YouTurn(
            text: jsonStr(m, 'text'),
            at: jsonOptInt(m, 'at'),
            answered: jsonBool(m, 'answered'),
            queued: m['queued'] == true,
            media: m['media'] == null
                ? const []
                : jsonObjectList(m, 'media').map(Media.fromJson).toList(growable: false),
          ),
        'agent' => AgentTurn(
            text: jsonStr(m, 'text'),
            complete: jsonBool(m, 'complete'),
            media: m['media'] == null
                ? const []
                : jsonObjectList(m, 'media').map(Media.fromJson).toList(growable: false),
          ),
        'tool' => ToolTurn(verb: jsonStr(m, 'verb'), title: jsonStr(m, 'title')),
        'note' => NoteTurn(text: jsonStr(m, 'text')),
        'compacted' => CompactedTurn(at: jsonOptInt(m, 'at')),
        final other => throw FormatException('unknown turn kind: $other'),
      };

  Map<String, Object?> toJson();
}

/// `file` is anything picked from the phone's files (Open Design decision AY).
enum MediaKind { photo, video, file }

/// A photo, video or file in a message.
final class Media {
  const Media({required this.id, required this.kind, this.file});

  factory Media.fromJson(Map<String, Object?> m) {
    final kind = switch (jsonStr(m, 'kind')) {
      'photo' => MediaKind.photo,
      'video' => MediaKind.video,
      'file' => MediaKind.file,
      final other => throw FormatException('unknown media kind: $other'),
    };
    final file = m['file'] == null ? null : FileInfo.fromJson(jsonMap(m, 'file'));
    if (kind == MediaKind.file && file == null) throw const FormatException('a file without its name');
    return Media(id: jsonStr(m, 'id'), kind: kind, file: file);
  }

  /// Lowercase hex SHA-256 of the file; the key of its preview on this phone.
  final String id;
  final MediaKind kind;

  /// Set for a [MediaKind.file] only.
  final FileInfo? file;

  Map<String, Object?> toJson() => {'id': id, 'kind': kind.name, if (file case final f?) 'file': f.toJson()};
}

/// A file as it was picked on the phone.
final class FileInfo {
  const FileInfo({required this.name, required this.bytes});

  factory FileInfo.fromJson(Map<String, Object?> m) => FileInfo(name: jsonStr(m, 'name'), bytes: jsonInt(m, 'bytes'));

  final String name;
  final int bytes;

  Map<String, Object?> toJson() => {'name': name, 'bytes': bytes};
}

/// A file named in a [SendMsg]: its upload name and the name it was picked with.
final class SentFile {
  const SentFile({required this.upload, required this.name});

  final String upload;
  final String name;

  Map<String, Object?> toJson() => {'upload': upload, 'name': name};
}

final class YouTurn extends Turn {
  const YouTurn({
    required this.text,
    required this.at,
    required this.answered,
    this.queued = false,
    this.media = const [],
  });

  final String text;

  /// Unix seconds, when herdr reported one.
  final int? at;

  /// True when this message answered a question.
  final bool answered;

  /// The harness holds it for a later turn.
  final bool queued;

  /// Photos and videos sent with it, in order.
  final List<Media> media;

  @override
  Map<String, Object?> toJson() => {
        'kind': 'you',
        'text': text,
        'at': at,
        'answered': answered,
        'queued': queued,
        if (media.isNotEmpty) 'media': [for (final m in media) m.toJson()],
      };
}

final class AgentTurn extends Turn {
  const AgentTurn({required this.text, required this.complete, this.media = const []});

  /// Markdown as the harness wrote it; still arriving while [complete] is false.
  final String text;
  final bool complete;

  /// The photos and videos the reply names, in order; the host reads them out
  /// of the text and removes what it drew from it.
  final List<Media> media;

  @override
  Map<String, Object?> toJson() => {
        'kind': 'agent',
        'text': text,
        'complete': complete,
        if (media.isNotEmpty) 'media': [for (final item in media) item.toJson()],
      };
}

final class ToolTurn extends Turn {
  const ToolTurn({required this.verb, required this.title});

  final String verb;
  final String title;

  @override
  Map<String, Object?> toJson() => {'kind': 'tool', 'verb': verb, 'title': title};
}

/// A notice the harness gave the agent on its own (a job ended, a subagent reported).
final class NoteTurn extends Turn {
  const NoteTurn({required this.text});

  final String text;

  @override
  Map<String, Object?> toJson() => {'kind': 'note', 'text': text};
}

/// The turns above were summarised to free context; they stay readable.
final class CompactedTurn extends Turn {
  const CompactedTurn({required this.at});

  /// Unix seconds.
  final int? at;

  @override
  Map<String, Object?> toJson() => {'kind': 'compacted', 'at': at};
}

/// What a workspace's canvas draws that its log does not say, built from the
/// whole channel. Sent after a watched channel's log and again when it
/// changes; each one replaces the last.
final class WorkspaceCanvas {
  const WorkspaceCanvas({this.goals = const [], this.notes = const [], this.thoughts = const []});

  factory WorkspaceCanvas.fromJson(Map<String, Object?> m) => WorkspaceCanvas(
        goals: jsonOptObjectList(m, 'goals').map(GoalStanding.fromJson).toList(growable: false),
        notes: jsonOptObjectList(m, 'notes').map(CanvasNote.fromJson).toList(growable: false),
        thoughts: jsonOptObjectList(m, 'thoughts').map(Thought.fromJson).toList(growable: false),
      );

  /// Every open goal and every finished one still on the shelf, oldest first.
  final List<GoalStanding> goals;

  /// The notes not discarded, oldest first.
  final List<CanvasNote> notes;

  /// What headless agents were asked about the notes, oldest first.
  final List<Thought> thoughts;

  Map<String, Object?> toJson() => {
        if (goals.isNotEmpty) 'goals': [for (final g in goals) g.toJson()],
        if (notes.isNotEmpty) 'notes': [for (final n in notes) n.toJson()],
        if (thoughts.isNotEmpty) 'thoughts': [for (final t in thoughts) t.toJson()],
      };
}

/// Where a goal stands with the person.
final class GoalStanding {
  const GoalStanding({
    required this.id,
    required this.title,
    required this.state,
    required this.at,
    this.stalled = false,
    this.parked,
    this.waits,
    this.reviewed,
    this.fresh = false,
    this.finishedAt,
    this.result,
    this.pr,
    required this.movedAt,
    this.moves = const [],
    this.links = const [],
  });

  factory GoalStanding.fromJson(Map<String, Object?> m) => GoalStanding(
        id: jsonStr(m, 'id'),
        title: jsonStr(m, 'title'),
        state: TaskState.fromJson(jsonStr(m, 'state')),
        at: jsonInt(m, 'at'),
        stalled: m['stalled'] == true,
        parked: jsonOptInt(m, 'parked'),
        waits: jsonOptStr(m, 'waits') == null ? null : Waits.fromJson(jsonStr(m, 'waits')),
        reviewed: jsonOptInt(m, 'reviewed'),
        fresh: m['fresh'] == true,
        finishedAt: jsonOptInt(m, 'finished_at'),
        result: jsonOptStr(m, 'result'),
        pr: jsonOptMap(m, 'pr') == null ? null : PullRequest.fromJson(jsonMap(m, 'pr')),
        movedAt: jsonInt(m, 'moved_at'),
        moves: jsonOptObjectList(m, 'moves').map(Move.fromJson).toList(growable: false),
        links: jsonOptStrList(m, 'links'),
      );

  final String id;
  final String title;
  final TaskState state;
  final int at;

  /// Its lead went idle without finishing it.
  final bool stalled;

  /// When the person parked it.
  final int? parked;

  /// Done by its agents, not yet by the person.
  final Waits? waits;
  final int? reviewed;

  /// Finished news the person has not put away.
  final bool fresh;
  final int? finishedAt;
  final String? result;
  final PullRequest? pr;

  /// When anything last happened in it, Unix seconds.
  final int movedAt;

  /// What happened in it, oldest first, the newest few.
  final List<Move> moves;

  /// Other goals linked to this one, oldest first.
  final List<String> links;

  Map<String, Object?> toJson() => {
        'id': id,
        'title': title,
        'state': state.json,
        'at': at,
        if (stalled) 'stalled': true,
        'parked': ?parked,
        if (waits case final waits?) 'waits': waits.json,
        'reviewed': ?reviewed,
        if (fresh) 'fresh': true,
        'finished_at': ?finishedAt,
        'result': ?result,
        if (pr case final pr?) 'pr': pr.toJson(),
        'moved_at': movedAt,
        if (moves.isNotEmpty) 'moves': [for (final m in moves) m.toJson()],
        if (links.isNotEmpty) 'links': links,
      };
}

/// What a finished goal still asks of the person.
enum Waits {
  /// A pull request to review.
  review,

  /// Drafts to read.
  read;

  static Waits fromJson(String raw) => _named(values, raw, 'waits');
  String get json => _snake(name);
}

final class Move {
  const Move({required this.at, required this.what, this.task});

  factory Move.fromJson(Map<String, Object?> m) =>
      Move(at: jsonInt(m, 'at'), what: Moved.fromJson(jsonStr(m, 'what')), task: jsonOptStr(m, 'task'));

  final int at;
  final Moved what;

  /// Null when it happened to the goal itself.
  final String? task;

  Map<String, Object?> toJson() => {'at': at, 'what': what.json, 'task': ?task};
}

enum Moved {
  started,
  done,
  failed,

  /// A question waits since then.
  asked,
  finished;

  static Moved fromJson(String raw) => _named(values, raw, 'move');
  String get json => _snake(name);
}

/// What the person does to a goal from its card or the shelf.
enum GoalAct {
  nudge,
  restart,
  park,
  unpark,
  reviewed,
  putAway;

  static GoalAct fromJson(String raw) => _named(values, raw, 'goal act');
  String get json => _snake(name);
}

/// A note of a workspace: typed or said, brought in from another app, or an
/// agent's finding.
final class CanvasNote {
  const CanvasNote({
    required this.id,
    required this.by,
    required this.at,
    required this.text,
    this.media = const [],
    this.goal,
    this.told = false,
    this.brought,
  });

  factory CanvasNote.fromJson(Map<String, Object?> m) => CanvasNote(
        id: jsonStr(m, 'id'),
        by: Author.fromJson(jsonMap(m, 'by')),
        at: jsonInt(m, 'at'),
        text: jsonStr(m, 'text'),
        media: jsonOptObjectList(m, 'media').map(Media.fromJson).toList(growable: false),
        goal: jsonOptStr(m, 'goal'),
        told: m['told'] == true,
        brought: jsonOptMap(m, 'brought') == null ? null : Brought.fromJson(jsonMap(m, 'brought')),
      );

  final String id;
  final Author by;
  final int at;
  final String text;
  final List<Media> media;

  /// The goal it was handed to; null while loose.
  final String? goal;

  /// That goal's lead has heard of it.
  final bool told;

  /// Set for a note shared in from another app.
  final Brought? brought;

  Map<String, Object?> toJson() => {
        'id': id,
        'by': by.toJson(),
        'at': at,
        'text': text,
        if (media.isNotEmpty) 'media': [for (final m in media) m.toJson()],
        'goal': ?goal,
        if (told) 'told': true,
        if (brought case final brought?) 'brought': brought.toJson(),
      };
}

enum BroughtKind {
  text,
  link,
  file;

  static BroughtKind fromJson(String raw) => _named(values, raw, 'brought kind');
  String get json => name;
}

/// What this phone shares into Redil from another app.
final class BroughtIn {
  const BroughtIn({required this.kind, this.from});

  factory BroughtIn.fromJson(Map<String, Object?> m) =>
      BroughtIn(kind: BroughtKind.fromJson(jsonStr(m, 'kind')), from: jsonOptStr(m, 'from'));

  final BroughtKind kind;

  /// The app it came from, by its label.
  final String? from;

  Map<String, Object?> toJson() => {'kind': kind.json, 'from': ?from};
}

final class Brought {
  const Brought({required this.what, this.waiting = false, this.suggested});

  factory Brought.fromJson(Map<String, Object?> m) => Brought(
        what: BroughtIn.fromJson(m),
        waiting: m['waiting'] == true,
        suggested: jsonOptStr(m, 'suggested'),
      );

  final BroughtIn what;

  /// Still waiting in the tray.
  final bool waiting;

  /// The open goal whose title it reads closest to, while it waits.
  final String? suggested;

  Map<String, Object?> toJson() =>
      {...what.toJson(), if (waiting) 'waiting': true, 'suggested': ?suggested};
}

/// What the person does with notes. Nothing is deleted.
sealed class NoteAct {
  const NoteAct();

  factory NoteAct.fromJson(Map<String, Object?> m) => switch (jsonStr(m, 'do')) {
        'discard' => const DiscardNotes(),
        'restore' => const RestoreNotes(),
        'file' => FileNotes(jsonStr(m, 'goal')),
        'unfile' => const UnfileNotes(),
        'place' => const PlaceNotes(),
        final other => throw FormatException('unknown note act: $other'),
      };

  Map<String, Object?> toJson();
}

/// Off the canvas, until [RestoreNotes]. Also dismisses a thought, by its id.
final class DiscardNotes extends NoteAct {
  const DiscardNotes();

  @override
  Map<String, Object?> toJson() => {'do': 'discard'};
}

final class RestoreNotes extends NoteAct {
  const RestoreNotes();

  @override
  Map<String, Object?> toJson() => {'do': 'restore'};
}

/// Hand them to an open goal, whose lead is told.
final class FileNotes extends NoteAct {
  const FileNotes(this.goal);

  final String goal;

  @override
  Map<String, Object?> toJson() => {'do': 'file', 'goal': goal};
}

final class UnfileNotes extends NoteAct {
  const UnfileNotes();

  @override
  Map<String, Object?> toJson() => {'do': 'unfile'};
}

/// Move something brought in from the tray to the canvas.
final class PlaceNotes extends NoteAct {
  const PlaceNotes();

  @override
  Map<String, Object?> toJson() => {'do': 'place'};
}

enum ThinkKind {
  /// Think the notes through and say what it makes of them.
  think,

  /// Propose bundles of them.
  sort;

  static ThinkKind fromJson(String raw) => _named(values, raw, 'think kind');
  String get json => name;
}

/// One request to a headless agent that reads the notes and the workspace and
/// changes nothing. A follow-up is a post in the thread [id].
final class Thought {
  const Thought({
    required this.id,
    required this.at,
    required this.kind,
    required this.notes,
    required this.state,
    this.by,
    this.said = const [],
    this.bundles = const [],
  });

  factory Thought.fromJson(Map<String, Object?> m) => Thought(
        id: jsonStr(m, 'id'),
        at: jsonInt(m, 'at'),
        kind: ThinkKind.fromJson(jsonStr(m, 'kind')),
        notes: jsonStrList(m, 'notes'),
        state: ThoughtState.fromJson(jsonMap(m, 'state')),
        by: jsonOptMap(m, 'by') == null ? null : Author.fromJson(jsonMap(m, 'by')),
        said: jsonOptObjectList(m, 'said').map(Said.fromJson).toList(growable: false),
        bundles: jsonOptObjectList(m, 'bundles').map(Bundle.fromJson).toList(growable: false),
      );

  final String id;
  final int at;
  final ThinkKind kind;

  /// The notes it was asked about.
  final List<String> notes;
  final ThoughtState state;

  /// The agent that answered last.
  final Author? by;

  /// For [ThinkKind.think]: what was said, oldest first.
  final List<Said> said;

  /// For [ThinkKind.sort]: the newest proposal.
  final List<Bundle> bundles;

  Map<String, Object?> toJson() => {
        'id': id,
        'at': at,
        'kind': kind.json,
        'notes': notes,
        'state': state.toJson(),
        if (by case final by?) 'by': by.toJson(),
        if (said.isNotEmpty) 'said': [for (final s in said) s.toJson()],
        if (bundles.isNotEmpty) 'bundles': [for (final b in bundles) b.toJson()],
      };
}

sealed class ThoughtState {
  const ThoughtState();

  factory ThoughtState.fromJson(Map<String, Object?> m) => switch (jsonStr(m, 'is')) {
        'thinking' => const ThoughtThinking(),
        'answered' => const ThoughtAnswered(),
        'failed' => ThoughtFailed(jsonStr(m, 'reason')),
        final other => throw FormatException('unknown thought state: $other'),
      };

  Map<String, Object?> toJson();
}

final class ThoughtThinking extends ThoughtState {
  const ThoughtThinking();

  @override
  Map<String, Object?> toJson() => {'is': 'thinking'};
}

final class ThoughtAnswered extends ThoughtState {
  const ThoughtAnswered();

  @override
  Map<String, Object?> toJson() => {'is': 'answered'};
}

/// It could not answer; a follow-up tries again.
final class ThoughtFailed extends ThoughtState {
  const ThoughtFailed(this.reason);

  final String reason;

  @override
  Map<String, Object?> toJson() => {'is': 'failed', 'reason': reason};
}

enum SaidKind {
  you,
  option,
  risk,
  asks,
  then,
  plain;

  static SaidKind fromJson(String raw) => _named(values, raw, 'said kind');
  String get json => name;
}

final class Said {
  const Said({
    required this.at,
    required this.by,
    required this.kind,
    required this.text,
    this.goal,
    this.choices = const [],
  });

  factory Said.fromJson(Map<String, Object?> m) => Said(
        at: jsonInt(m, 'at'),
        by: Author.fromJson(jsonMap(m, 'by')),
        kind: SaidKind.fromJson(jsonStr(m, 'kind')),
        text: jsonStr(m, 'text'),
        goal: jsonOptStr(m, 'goal'),
        choices: jsonOptStrList(m, 'choices'),
      );

  final int at;
  final Author by;
  final SaidKind kind;
  final String text;

  /// The open goal this belongs to, which the app offers to add the notes to.
  final String? goal;

  /// The answers an [SaidKind.asks] offers.
  final List<String> choices;

  Map<String, Object?> toJson() => {
        'at': at,
        'by': by.toJson(),
        'kind': kind.json,
        'text': text,
        'goal': ?goal,
        if (choices.isNotEmpty) 'choices': choices,
      };
}

/// A proposal of a sort: nothing moves until the person acts on it.
final class Bundle {
  const Bundle({required this.notes, required this.into});

  factory Bundle.fromJson(Map<String, Object?> m) =>
      Bundle(notes: jsonStrList(m, 'notes'), into: BundleInto.fromJson(jsonMap(m, 'into')));

  final List<String> notes;
  final BundleInto into;

  Map<String, Object?> toJson() => {'notes': notes, 'into': into.toJson()};
}

sealed class BundleInto {
  const BundleInto();

  factory BundleInto.fromJson(Map<String, Object?> m) => switch (jsonStr(m, 'is')) {
        'goal' => IntoGoal(jsonStr(m, 'goal')),
        'new' => IntoNewGoal(jsonStr(m, 'title')),
        'keep' => const IntoKeep(),
        final other => throw FormatException('unknown bundle: $other'),
      };

  Map<String, Object?> toJson();
}

final class IntoGoal extends BundleInto {
  const IntoGoal(this.goal);

  final String goal;

  @override
  Map<String, Object?> toJson() => {'is': 'goal', 'goal': goal};
}

final class IntoNewGoal extends BundleInto {
  const IntoNewGoal(this.title);

  final String title;

  @override
  Map<String, Object?> toJson() => {'is': 'new', 'title': title};
}

final class IntoKeep extends BundleInto {
  const IntoKeep();

  @override
  Map<String, Object?> toJson() => {'is': 'keep'};
}

sealed class ClientMsg {
  const ClientMsg();

  factory ClientMsg.fromJson(Map<String, Object?> m) {
    final type = jsonStr(m, 'type');
    switch (type) {
      case 'hello':
        return Hello(proto: jsonInt(m, 'proto'), client: jsonStr(m, 'client'), session: jsonOptStr(m, 'session'));
      case 'list_sessions':
        return const ListSessions();
      case 'tell_lead':
        return TellLeadMsg(jsonStr(m, 'notice'));
      case 'watch':
        return Watch(jsonStr(m, 'pane'));
      case 'unwatch':
        return Unwatch(jsonStr(m, 'pane'));
      case 'answer':
        return AnswerMsg(
          pane: jsonStr(m, 'pane'),
          episode: jsonInt(m, 'episode'),
          answer: _answer(jsonMap(m, 'answer')),
        );
      case 'send':
        return SendMsg(
          pane: jsonStr(m, 'pane'),
          text: jsonStr(m, 'text'),
          media: m['media'] == null ? const [] : jsonStrList(m, 'media'),
          files: m['files'] == null
              ? const []
              : [for (final f in jsonObjectList(m, 'files')) SentFile(upload: jsonStr(f, 'upload'), name: jsonStr(f, 'name'))],
          request: m['request'] == null ? null : jsonInt(m, 'request'),
        );
      case 'fetch_preview':
        return FetchPreview(jsonStr(m, 'id'));
      case 'upload':
        return UploadMsg(
          name: jsonStr(m, 'name'),
          offset: jsonInt(m, 'offset'),
          data: jsonStr(m, 'data'),
          last: jsonBool(m, 'last'),
        );
      case 'opened':
        return OpenedMsg(
          pane: jsonStr(m, 'pane'),
          completionSeq: jsonInt(m, 'completion_seq'),
        );
      case 'start':
        return StartMsg(
          request: jsonInt(m, 'request'),
          workspace: jsonStr(m, 'workspace'),
          kind: jsonStr(m, 'kind'),
        );
      case 'start_lead':
        return StartLeadMsg(
          request: jsonInt(m, 'request'),
          workspace: jsonStr(m, 'workspace'),
        );
      case 'stop':
        return StopMsg(jsonStr(m, 'pane'));
      case 'close_workspace':
        return CloseWorkspaceMsg(request: jsonInt(m, 'request'), workspace: jsonStr(m, 'workspace'));
      case 'terminate':
        return TerminateMsg(request: jsonInt(m, 'request'), pane: jsonStr(m, 'pane'));
      case 'create_workspace':
        return CreateWorkspaceMsg(
          request: jsonInt(m, 'request'),
          cwd: jsonStr(m, 'cwd'),
          label: m['label'] == null ? null : jsonStr(m, 'label'),
        );
      case 'create_worktree':
        return CreateWorktreeMsg(
          request: jsonInt(m, 'request'),
          workspace: jsonStr(m, 'workspace'),
          branch: jsonStr(m, 'branch'),
          base: jsonOptStr(m, 'base'),
          start: jsonOptStr(m, 'start'),
        );
      case 'watch_channel':
        return WatchChannel(jsonStr(m, 'channel'));
      case 'unwatch_channel':
        return UnwatchChannel(jsonStr(m, 'channel'));
      case 'read_older':
        return ReadOlder(channel: jsonStr(m, 'channel'), before: jsonStr(m, 'before'));
      case 'post':
        return PostMsg(
          request: jsonInt(m, 'request'),
          channel: jsonStr(m, 'channel'),
          text: jsonStr(m, 'text'),
          thread: jsonOptStr(m, 'thread'),
          mentions: jsonOptStrList(m, 'mentions'),
          media: jsonOptStrList(m, 'media'),
          files: [
            for (final f in jsonOptObjectList(m, 'files'))
              SentFile(upload: jsonStr(f, 'upload'), name: jsonStr(f, 'name')),
          ],
          resume: m['resume'] == true,
          terms: jsonOptMap(m, 'terms') == null ? null : GoalTerms.fromJson(jsonMap(m, 'terms')),
          agrees: jsonOptStr(m, 'agrees'),
          hardline: jsonOptStr(m, 'hardline') == null ? null : HardLineAnswer.fromJson(jsonStr(m, 'hardline')),
          notes: jsonOptStrList(m, 'notes'),
        );
      case 'goal_act':
        return GoalActMsg(
          request: jsonInt(m, 'request'),
          channel: jsonStr(m, 'channel'),
          goal: jsonStr(m, 'goal'),
          act: GoalAct.fromJson(jsonStr(m, 'act')),
        );
      case 'link_goals':
        return LinkGoalsMsg(
          request: jsonInt(m, 'request'),
          channel: jsonStr(m, 'channel'),
          a: jsonStr(m, 'a'),
          b: jsonStr(m, 'b'),
          unlink: m['unlink'] == true,
        );
      case 'add_note':
        return AddNoteMsg(
          request: jsonInt(m, 'request'),
          channel: jsonStr(m, 'channel'),
          text: jsonStr(m, 'text'),
          media: jsonOptStrList(m, 'media'),
          files: [
            for (final f in jsonOptObjectList(m, 'files'))
              SentFile(upload: jsonStr(f, 'upload'), name: jsonStr(f, 'name')),
          ],
          brought: jsonOptMap(m, 'brought') == null ? null : BroughtIn.fromJson(jsonMap(m, 'brought')),
        );
      case 'edit_note':
        return EditNoteMsg(
          request: jsonInt(m, 'request'),
          channel: jsonStr(m, 'channel'),
          note: jsonStr(m, 'note'),
          text: jsonStr(m, 'text'),
          keep: jsonOptStrList(m, 'keep'),
          media: jsonOptStrList(m, 'media'),
          files: [
            for (final f in jsonOptObjectList(m, 'files'))
              SentFile(upload: jsonStr(f, 'upload'), name: jsonStr(f, 'name')),
          ],
        );
      case 'note_act':
        return NoteActMsg(
          request: jsonInt(m, 'request'),
          channel: jsonStr(m, 'channel'),
          notes: jsonStrList(m, 'notes'),
          act: NoteAct.fromJson(jsonMap(m, 'act')),
        );
      case 'think':
        return ThinkMsg(
          request: jsonInt(m, 'request'),
          channel: jsonStr(m, 'channel'),
          kind: ThinkKind.fromJson(jsonStr(m, 'kind')),
          notes: jsonStrList(m, 'notes'),
        );
      case 'resume':
        return ResumeMsg(
          request: jsonInt(m, 'request'),
          channel: jsonStr(m, 'channel'),
          task: jsonStr(m, 'task'),
        );
      case 'close_goal':
        return CloseGoalMsg(
          request: jsonInt(m, 'request'),
          channel: jsonStr(m, 'channel'),
          goal: jsonStr(m, 'goal'),
        );
      case 'read_channel_settings':
        return ReadChannelSettingsMsg(jsonStr(m, 'channel'));
      case 'set_channel_settings':
        return SetChannelSettingsMsg(
          request: jsonInt(m, 'request'),
          channel: jsonStr(m, 'channel'),
          role: AgentRole.fromJson(jsonStr(m, 'role')),
          choice: jsonOptMap(m, 'choice') == null ? null : RoleChoice.fromJson(jsonMap(m, 'choice')),
        );
      case 'read_models':
        return ReadModelsMsg(jsonStr(m, 'harness'));
      case 'register_push':
        return RegisterPushMsg(request: jsonInt(m, 'request'), push: PushRegistration.fromJson(jsonMap(m, 'push')));
      case 'unregister_push':
        return UnregisterPushMsg(request: jsonInt(m, 'request'), key: jsonStr(m, 'key'));
      default:
        throw FormatException('unknown client message: $type');
    }
  }

  static Answer _answer(Map<String, Object?> m) => switch (jsonStr(m, 'kind')) {
        'allow' => const AllowAnswer(),
        'deny' => const DenyAnswer(),
        'pick' => PickAnswer(jsonInt(m, 'value')),
        'reply' => ReplyAnswer(jsonStr(m, 'value')),
        final other => throw FormatException('unknown answer: $other'),
      };

  Map<String, Object?> toJson();
}

final class Hello extends ClientMsg {
  const Hello({required this.proto, required this.client, this.session});

  final int proto;
  final String client;

  /// The herdr session this connection serves; null asks for the host's own.
  /// The host answers with the session it serves in [Welcome].
  final String? session;

  @override
  Map<String, Object?> toJson() => {
        'type': 'hello',
        'proto': proto,
        'client': client,
        if (session != null) 'session': session,
      };
}

/// Asks for the host's running herdr sessions; answered by [SessionsMsg].
final class ListSessions extends ClientMsg {
  const ListSessions();

  @override
  Map<String, Object?> toJson() => {'type': 'list_sessions'};
}

final class Watch extends ClientMsg {
  const Watch(this.pane);

  final String pane;

  @override
  Map<String, Object?> toJson() => {'type': 'watch', 'pane': pane};
}

final class Unwatch extends ClientMsg {
  const Unwatch(this.pane);

  final String pane;

  @override
  Map<String, Object?> toJson() => {'type': 'unwatch', 'pane': pane};
}

final class AnswerMsg extends ClientMsg {
  const AnswerMsg({required this.pane, required this.episode, required this.answer});

  final String pane;
  final int episode;
  final Answer answer;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'answer', 'pane': pane, 'episode': episode, 'answer': answer.toJson()};
}

final class SendMsg extends ClientMsg {
  const SendMsg({required this.pane, required this.text, this.media = const [], this.files = const [], this.request});

  final String pane;
  final String text;

  /// Upload names (`<id>.<ext>`) that finished before this message.
  final List<String> media;

  /// The uploads in [media] that are files, with the names they were picked with.
  final List<SentFile> files;

  /// Comes back in a `SendFailed` when the message does not reach the agent.
  final int? request;

  @override
  Map<String, Object?> toJson() => {
        'type': 'send',
        'pane': pane,
        'text': text,
        if (media.isNotEmpty) 'media': media,
        if (files.isNotEmpty) 'files': [for (final f in files) f.toJson()],
        if (request != null) 'request': request,
      };
}

/// One chunk of an upload; [offset] is where the base64 [data] starts in the file.
final class UploadMsg extends ClientMsg {
  const UploadMsg({required this.name, required this.offset, required this.data, required this.last});

  final String name;
  final int offset;
  final String data;
  final bool last;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'upload', 'name': name, 'offset': offset, 'data': data, 'last': last};
}

/// Ask for the preview of a photo or video the host named; it answers a
/// [PreviewMsg] in chunks or a [PreviewFailedMsg].
final class FetchPreview extends ClientMsg {
  const FetchPreview(this.id);

  final String id;

  @override
  Map<String, Object?> toJson() => {'type': 'fetch_preview', 'id': id};
}

/// Start streaming a channel's log ([ChannelMsg]) (decision BG).
final class WatchChannel extends ClientMsg {
  const WatchChannel(this.channel);

  final String channel;

  @override
  Map<String, Object?> toJson() => {'type': 'watch_channel', 'channel': channel};
}

final class UnwatchChannel extends ClientMsg {
  const UnwatchChannel(this.channel);

  final String channel;

  @override
  Map<String, Object?> toJson() => {'type': 'unwatch_channel', 'channel': channel};
}

/// The page of [channel]'s log before message [before], the oldest board
/// message the phone holds (decision BN).
final class ReadOlder extends ClientMsg {
  const ReadOlder({required this.channel, required this.before});

  final String channel;
  final String before;

  @override
  Map<String, Object?> toJson() => {'type': 'read_older', 'channel': channel, 'before': before};
}

/// Post to a channel as the person: at the top level, or in [thread]. The text
/// writes each mention as `@[<pane id>]`, and [mentions] lists those panes.
/// With [resume], [thread] is a task on hold and the reply lifts the hold.
final class PostMsg extends ClientMsg {
  const PostMsg({
    required this.request,
    required this.channel,
    required this.text,
    this.thread,
    this.mentions = const [],
    this.media = const [],
    this.files = const [],
    this.resume = false,
    this.terms,
    this.agrees,
    this.hardline,
    this.notes = const [],
  });

  /// Comes back in a `PostFailed` when the board does not take it.
  final int request;
  final String channel;
  final String text;
  final String? thread;
  final List<String> mentions;

  /// Upload names (`<id>.<ext>`) that finished before this message.
  final List<String> media;
  final List<SentFile> files;
  final bool resume;

  /// At the top level: the goal's terms (decision BX).
  final GoalTerms? terms;

  /// In a goal's thread: the read-back this reply says Looks right to.
  final String? agrees;

  /// With [thread] a task held on a hard line: the answer to its question.
  /// [HardLineAnswer.deny] carries its words in [text].
  final HardLineAnswer? hardline;

  /// At the top level: the notes this goal was gathered from.
  final List<String> notes;

  @override
  Map<String, Object?> toJson() => {
        'type': 'post',
        'request': request,
        'channel': channel,
        'text': text,
        'thread': ?thread,
        if (mentions.isNotEmpty) 'mentions': mentions,
        if (media.isNotEmpty) 'media': media,
        if (files.isNotEmpty) 'files': [for (final f in files) f.toJson()],
        if (resume) 'resume': true,
        if (terms case final terms?) 'terms': terms.toJson(),
        'agrees': ?agrees,
        if (hardline case final hardline?) 'hardline': hardline.json,
        if (notes.isNotEmpty) 'notes': notes,
      };
}

/// Do something to a goal. Answered by [CanvasActedMsg] or [CanvasActFailedMsg].
final class GoalActMsg extends ClientMsg {
  const GoalActMsg({required this.request, required this.channel, required this.goal, required this.act});

  final int request;
  final String channel;
  final String goal;
  final GoalAct act;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'goal_act', 'request': request, 'channel': channel, 'goal': goal, 'act': act.json};
}

/// Link or unlink two goals in [channel]. Answered by [CanvasActedMsg] or
/// [CanvasActFailedMsg].
final class LinkGoalsMsg extends ClientMsg {
  const LinkGoalsMsg({
    required this.request,
    required this.channel,
    required this.a,
    required this.b,
    this.unlink = false,
  });

  final int request;
  final String channel;
  final String a;
  final String b;
  final bool unlink;

  @override
  Map<String, Object?> toJson() => {
        'type': 'link_goals',
        'request': request,
        'channel': channel,
        'a': a,
        'b': b,
        if (unlink) 'unlink': true,
      };
}

/// Keep a note in the workspace; with [brought] it waits in the tray.
/// Answered by [CanvasActedMsg] with its id, or [CanvasActFailedMsg].
final class AddNoteMsg extends ClientMsg {
  const AddNoteMsg({
    required this.request,
    required this.channel,
    required this.text,
    this.media = const [],
    this.files = const [],
    this.brought,
  });

  final int request;
  final String channel;
  final String text;

  /// Upload names that finished before this message.
  final List<String> media;
  final List<SentFile> files;
  final BroughtIn? brought;

  @override
  Map<String, Object?> toJson() => {
        'type': 'add_note',
        'request': request,
        'channel': channel,
        'text': text,
        if (media.isNotEmpty) 'media': media,
        if (files.isNotEmpty) 'files': [for (final f in files) f.toJson()],
        if (brought case final brought?) 'brought': brought.toJson(),
      };
}

/// A note of yours typed over: the host keeps [note]'s media named in [keep],
/// and adds the uploads, and the note keeps its id. Answered by
/// [CanvasActedMsg] with that id, or [CanvasActFailedMsg].
final class EditNoteMsg extends ClientMsg {
  const EditNoteMsg({
    required this.request,
    required this.channel,
    required this.note,
    required this.text,
    this.keep = const [],
    this.media = const [],
    this.files = const [],
  });

  final int request;
  final String channel;
  final String note;
  final String text;

  /// Media ids of [note] it still carries.
  final List<String> keep;

  /// Upload names that finished before this message.
  final List<String> media;
  final List<SentFile> files;

  @override
  Map<String, Object?> toJson() => {
        'type': 'edit_note',
        'request': request,
        'channel': channel,
        'note': note,
        'text': text,
        if (keep.isNotEmpty) 'keep': keep,
        if (media.isNotEmpty) 'media': media,
        if (files.isNotEmpty) 'files': [for (final f in files) f.toJson()],
      };
}

final class NoteActMsg extends ClientMsg {
  const NoteActMsg({required this.request, required this.channel, required this.notes, required this.act});

  final int request;
  final String channel;
  final List<String> notes;
  final NoteAct act;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'note_act', 'request': request, 'channel': channel, 'notes': notes, 'act': act.toJson()};
}

/// Ask a headless agent to think [notes] through, or to sort them. Answered by
/// [CanvasActedMsg] with the thought's id, or [CanvasActFailedMsg].
final class ThinkMsg extends ClientMsg {
  const ThinkMsg({required this.request, required this.channel, required this.kind, required this.notes});

  final int request;
  final String channel;
  final ThinkKind kind;
  final List<String> notes;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'think', 'request': request, 'channel': channel, 'kind': kind.json, 'notes': notes};
}

/// Tell the lead again about a [LeadNotice] that failed. Nothing is sent to
/// the worker again.
final class TellLeadMsg extends ClientMsg {
  const TellLeadMsg(this.notice);

  final String notice;

  @override
  Map<String, Object?> toJson() => {'type': 'tell_lead', 'notice': notice};
}

/// Lift a task's hold with no words.
final class ResumeMsg extends ClientMsg {
  const ResumeMsg({required this.request, required this.channel, required this.task});

  final int request;
  final String channel;
  final String task;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'resume', 'request': request, 'channel': channel, 'task': task};
}

/// Close a goal as the person (decision BO): it reads `canceled`.
final class CloseGoalMsg extends ClientMsg {
  const CloseGoalMsg({required this.request, required this.channel, required this.goal});

  final int request;
  final String channel;
  final String goal;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'close_goal', 'request': request, 'channel': channel, 'goal': goal};
}

/// Answered by [ChannelSettingsMsg].
final class ReadChannelSettingsMsg extends ClientMsg {
  const ReadChannelSettingsMsg(this.channel);

  final String channel;

  @override
  Map<String, Object?> toJson() => {'type': 'read_channel_settings', 'channel': channel};
}

/// Set what [role] of the channel starts on from its next goal; a null
/// [choice] goes back to the host default. Answered by [ChannelSettingsSetMsg]
/// after a [ChannelSettingsMsg], or [SetChannelSettingsFailedMsg].
final class SetChannelSettingsMsg extends ClientMsg {
  const SetChannelSettingsMsg({
    required this.request,
    required this.channel,
    required this.role,
    this.choice,
  });

  final int request;
  final String channel;
  final AgentRole role;
  final RoleChoice? choice;

  @override
  Map<String, Object?> toJson() => {
        'type': 'set_channel_settings',
        'request': request,
        'channel': channel,
        'role': role.json,
        if (choice case final choice?) 'choice': choice.toJson(),
      };
}

/// The models a harness offers: answered by [ModelsMsg].
final class ReadModelsMsg extends ClientMsg {
  const ReadModelsMsg(this.harness);

  final String harness;

  @override
  Map<String, Object?> toJson() => {'type': 'read_models', 'harness': harness};
}

final class OpenedMsg extends ClientMsg {
  const OpenedMsg({required this.pane, required this.completionSeq});

  final String pane;
  final int completionSeq;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'opened', 'pane': pane, 'completion_seq': completionSeq};
}

/// Start a launcher's agent in a new tab of a workspace; [request] comes back
/// in the host's `started` or `start_failed`.
final class StartMsg extends ClientMsg {
  const StartMsg({required this.request, required this.workspace, required this.kind});

  final int request;
  final String workspace;
  final String kind;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'start', 'request': request, 'workspace': workspace, 'kind': kind};
}

/// Start a 1-on-1 session in a new tab of [workspace] with its configured lead;
/// [request] comes back in the host's `started` or `start_failed`.
final class StartLeadMsg extends ClientMsg {
  const StartLeadMsg({required this.request, required this.workspace});

  final int request;
  final String workspace;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'start_lead', 'request': request, 'workspace': workspace};
}

/// Interrupt the agent's running turn with the harness's own interrupt keys.
final class StopMsg extends ClientMsg {
  const StopMsg(this.pane);

  final String pane;

  @override
  Map<String, Object?> toJson() => {'type': 'stop', 'pane': pane};
}

/// Stop an agent for good: herdr closes its pane. [request] comes back in the
/// host's `terminated` or `terminate_failed`.
final class TerminateMsg extends ClientMsg {
  const TerminateMsg({required this.request, required this.pane});

  final int request;
  final String pane;

  @override
  Map<String, Object?> toJson() => {'type': 'terminate', 'request': request, 'pane': pane};
}

/// Open a workspace at [cwd] (`~/…` or absolute, on the host), named [label]
/// or, without one, as herdr names it. [request] comes back in the host's
/// `workspace_created` or `create_workspace_failed`.
final class CreateWorkspaceMsg extends ClientMsg {
  const CreateWorkspaceMsg({required this.request, required this.cwd, this.label});

  final int request;
  final String cwd;
  final String? label;

  @override
  Map<String, Object?> toJson() => {
        'type': 'create_workspace',
        'request': request,
        'cwd': cwd,
        if (label != null) 'label': label,
      };
}

/// Branch [workspace], a project's main checkout, into a new worktree on
/// [branch], from [base] (HEAD without one). With [start], a launcher's kind,
/// that agent starts in the worktree. [request] comes back in the host's
/// `worktree_created` or `create_worktree_failed`.
final class CreateWorktreeMsg extends ClientMsg {
  const CreateWorktreeMsg({
    required this.request,
    required this.workspace,
    required this.branch,
    this.base,
    this.start,
  });

  final int request;
  final String workspace;
  final String branch;
  final String? base;
  final String? start;

  @override
  Map<String, Object?> toJson() => {
        'type': 'create_worktree',
        'request': request,
        'workspace': workspace,
        'branch': branch,
        if (base != null) 'base': base,
        if (start != null) 'start': start,
      };
}

sealed class ServerMsg {
  const ServerMsg();

  factory ServerMsg.fromJson(Map<String, Object?> m) {
    final type = jsonStr(m, 'type');
    switch (type) {
      case 'welcome':
        return Welcome(
          proto: jsonInt(m, 'proto'),
          host: jsonStr(m, 'host'),
          session: jsonStr(m, 'session'),
          mirrorArgv: jsonStrList(m, 'mirror_argv'),
          phoneSizing: m['phone_sizing'] == true,
          goalDoneNotes: m['goal_done_notes'] == true,
          // Hosts without a workspace menu cannot start anything: no launchers.
          launchers: m['launchers'] == null
              ? const []
              : jsonObjectList(m, 'launchers').map(Launcher.fromJson).toList(growable: false),
        );
      case 'fleet':
        return FleetMsg(Fleet.fromJson(m));
      case 'changed':
        return ChangedMsg(
          revision: jsonInt(m, 'revision'),
          workspace: jsonStr(m, 'workspace'),
          pane: Pane.fromJson(jsonMap(m, 'pane')),
        );
      case 'gone':
        return GoneMsg(revision: jsonInt(m, 'revision'), pane: jsonStr(m, 'pane'));
      case 'asked':
        return AskedMsg(Question.fromJson(m));
      case 'resolved':
        return ResolvedMsg(pane: jsonStr(m, 'pane'), episode: jsonInt(m, 'episode'));
      case 'turns':
        return TurnsMsg(
          pane: jsonStr(m, 'pane'),
          from: jsonInt(m, 'from'),
          turns: jsonObjectList(m, 'turns').map(Turn.fromJson).toList(growable: false),
        );
      case 'refused':
        return RefusedMsg(jsonStr(m, 'reason'));
      case 'received':
        return ReceivedMsg(name: jsonStr(m, 'name'), bytes: jsonInt(m, 'bytes'));
      case 'preview':
        return PreviewMsg(
          id: jsonStr(m, 'id'),
          width: jsonInt(m, 'width'),
          height: jsonInt(m, 'height'),
          seconds: jsonOptInt(m, 'seconds'),
          offset: jsonInt(m, 'offset'),
          data: jsonStr(m, 'data'),
          last: jsonBool(m, 'last'),
        );
      case 'preview_failed':
        return PreviewFailedMsg(id: jsonStr(m, 'id'), reason: jsonStr(m, 'reason'));
      case 'upload_failed':
        return UploadFailedMsg(name: jsonStr(m, 'name'), reason: jsonStr(m, 'reason'));
      case 'send_failed':
        return SendFailedMsg(pane: jsonStr(m, 'pane'), request: jsonInt(m, 'request'), reason: jsonStr(m, 'reason'));
      case 'working':
        final busy = jsonOptMap(m, 'busy');
        return WorkingMsg(pane: jsonStr(m, 'pane'), busy: busy == null ? null : Busy.fromJson(busy));
      case 'subagents':
        final processes = jsonOptMap(m, 'processes');
        return SubagentsMsg(
          pane: jsonStr(m, 'pane'),
          subagents: Subagents.fromJson(jsonMap(m, 'subagents')),
          processes: processes == null ? Processes.none : Processes.fromJson(processes),
        );
      case 'started':
        return StartedMsg(request: jsonInt(m, 'request'), pane: jsonStr(m, 'pane'));
      case 'start_failed':
        return StartFailedMsg(request: jsonInt(m, 'request'), reason: jsonStr(m, 'reason'));
      case 'workspace_closed':
        return WorkspaceClosedMsg(request: jsonInt(m, 'request'), workspace: jsonStr(m, 'workspace'));
      case 'close_workspace_failed':
        return CloseWorkspaceFailedMsg(request: jsonInt(m, 'request'), reason: jsonStr(m, 'reason'));
      case 'terminated':
        return TerminatedMsg(request: jsonInt(m, 'request'), pane: jsonStr(m, 'pane'));
      case 'terminate_failed':
        return TerminateFailedMsg(request: jsonInt(m, 'request'), reason: jsonStr(m, 'reason'));
      case 'workspace_created':
        return WorkspaceCreatedMsg(request: jsonInt(m, 'request'), workspace: jsonStr(m, 'workspace'));
      case 'create_workspace_failed':
        return CreateWorkspaceFailedMsg(request: jsonInt(m, 'request'), reason: jsonStr(m, 'reason'));
      case 'worktree_created':
        return WorktreeCreatedMsg(
          request: jsonInt(m, 'request'),
          workspace: jsonStr(m, 'workspace'),
          pane: jsonOptStr(m, 'pane'),
          startFailed: jsonOptStr(m, 'start_failed'),
        );
      case 'create_worktree_failed':
        return CreateWorktreeFailedMsg(request: jsonInt(m, 'request'), reason: jsonStr(m, 'reason'));
      case 'commands':
        return CommandsMsg(
          harness: Harness.fromJson(jsonMap(m, 'harness')),
          commands: jsonObjectList(m, 'commands').map(SlashCommand.fromJson).toList(growable: false),
        );
      case 'sessions':
        return SessionsMsg(
          jsonObjectList(m, 'sessions').map(SessionSummary.fromJson).toList(growable: false),
        );
      case 'channel':
        return ChannelMsg(
          channel: jsonStr(m, 'channel'),
          from: jsonInt(m, 'from'),
          entries: ChannelEntry.listFromJson(jsonOptObjectList(m, 'entries')),
          start: m['start'] == true,
        );
      case 'channel_older':
        return ChannelOlderMsg(
          channel: jsonStr(m, 'channel'),
          before: jsonStr(m, 'before'),
          entries: ChannelEntry.listFromJson(jsonOptObjectList(m, 'entries')),
          start: m['start'] == true,
        );
      case 'channel_older_failed':
        return ChannelOlderFailedMsg(
          channel: jsonStr(m, 'channel'),
          before: jsonStr(m, 'before'),
          reason: jsonStr(m, 'reason'),
        );
      case 'channel_failed':
        return ChannelFailedMsg(channel: jsonStr(m, 'channel'), reason: jsonStr(m, 'reason'));
      case 'posted':
        return PostedMsg(request: jsonInt(m, 'request'), id: jsonStr(m, 'id'));
      case 'post_failed':
        return PostFailedMsg(request: jsonInt(m, 'request'), reason: jsonStr(m, 'reason'));
      case 'resumed':
        return ResumedMsg(jsonInt(m, 'request'));
      case 'resume_failed':
        return ResumeFailedMsg(request: jsonInt(m, 'request'), reason: jsonStr(m, 'reason'));
      case 'goal_closed':
        return GoalClosedMsg(jsonInt(m, 'request'));
      case 'close_goal_failed':
        return CloseGoalFailedMsg(request: jsonInt(m, 'request'), reason: jsonStr(m, 'reason'));
      case 'channel_settings':
        return ChannelSettingsMsg(
          channel: jsonStr(m, 'channel'),
          lead: RoleSetting.fromJson(jsonMap(m, 'lead')),
          workers: RoleSetting.fromJson(jsonMap(m, 'workers')),
        );
      case 'channel_settings_set':
        return ChannelSettingsSetMsg(jsonInt(m, 'request'));
      case 'set_channel_settings_failed':
        return SetChannelSettingsFailedMsg(request: jsonInt(m, 'request'), reason: jsonStr(m, 'reason'));
      case 'models':
        final efforts = jsonOptMap(m, 'efforts');
        return ModelsMsg(
          harness: jsonStr(m, 'harness'),
          models: jsonObjectList(m, 'models').map(HarnessModel.fromJson).toList(growable: false),
          efforts: efforts == null ? null : Efforts.fromJson(efforts),
          failed: jsonOptStr(m, 'failed'),
        );
      case 'lead_notice':
        return LeadNoticeMsg(LeadNotice.fromJson(m));
      case 'canvas':
        return CanvasMsg(channel: jsonStr(m, 'channel'), canvas: WorkspaceCanvas.fromJson(jsonMap(m, 'canvas')));
      case 'canvas_acted':
        return CanvasActedMsg(request: jsonInt(m, 'request'), id: jsonOptStr(m, 'id'));
      case 'canvas_act_failed':
        return CanvasActFailedMsg(request: jsonInt(m, 'request'), reason: jsonStr(m, 'reason'));
      case 'push_registered':
        return PushRegisteredMsg(jsonInt(m, 'request'));
      case 'push_failed':
        return PushFailedMsg(request: jsonInt(m, 'request'), reason: jsonStr(m, 'reason'));
      case 'push':
        return PushMsg(PushEnvelope.fromJson(jsonMap(m, 'envelope')));
      default:
        throw FormatException('unknown server message: $type');
    }
  }

  Map<String, Object?> toJson();
}

final class Welcome extends ServerMsg {
  const Welcome({
    required this.proto,
    required this.host,
    required this.session,
    required this.mirrorArgv,
    this.phoneSizing = false,
    this.goalDoneNotes = false,
    this.launchers = const [],
  });

  final int proto;
  final String host;
  final String session;

  /// osewa session argv for a pane's raw view, with the literal `{pane}`.
  final List<String> mirrorArgv;
  final bool phoneSizing;

  /// The host knows [NotifyKind.done]; one that does not refuses a whole
  /// registration naming it.
  final bool goalDoneNotes;

  /// The agents this host can start; empty when it has no workspace menu.
  final List<Launcher> launchers;

  @override
  Map<String, Object?> toJson() => {
        'type': 'welcome',
        'proto': proto,
        'host': host,
        'session': session,
        'mirror_argv': mirrorArgv,
        if (phoneSizing) 'phone_sizing': true,
        if (goalDoneNotes) 'goal_done_notes': true,
        'launchers': launchers.map((l) => l.toJson()).toList(growable: false),
      };
}

final class FleetMsg extends ServerMsg {
  const FleetMsg(this.fleet);

  final Fleet fleet;

  @override
  Map<String, Object?> toJson() => {'type': 'fleet', ...fleet.toJson()};
}

final class ChangedMsg extends ServerMsg {
  const ChangedMsg({required this.revision, required this.workspace, required this.pane});

  final int revision;
  final String workspace;
  final Pane pane;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'changed', 'revision': revision, 'workspace': workspace, 'pane': pane.toJson()};
}

final class GoneMsg extends ServerMsg {
  const GoneMsg({required this.revision, required this.pane});

  final int revision;
  final String pane;

  @override
  Map<String, Object?> toJson() => {'type': 'gone', 'revision': revision, 'pane': pane};
}

final class AskedMsg extends ServerMsg {
  const AskedMsg(this.question);

  final Question question;

  @override
  Map<String, Object?> toJson() => {'type': 'asked', ...question.toJson()};
}

final class ResolvedMsg extends ServerMsg {
  const ResolvedMsg({required this.pane, required this.episode});

  final String pane;
  final int episode;

  @override
  Map<String, Object?> toJson() => {'type': 'resolved', 'pane': pane, 'episode': episode};
}

final class TurnsMsg extends ServerMsg {
  const TurnsMsg({required this.pane, required this.from, required this.turns});

  final String pane;

  /// Index of the first turn in this batch; 0 replaces everything the client had.
  final int from;
  final List<Turn> turns;

  @override
  Map<String, Object?> toJson() => {
        'type': 'turns',
        'pane': pane,
        'from': from,
        'turns': turns.map((t) => t.toJson()).toList(growable: false),
      };
}

/// A watched pane's status bar while it works; [busy] null once no turn runs.
final class WorkingMsg extends ServerMsg {
  const WorkingMsg({required this.pane, this.busy});

  final String pane;
  final Busy? busy;

  @override
  Map<String, Object?> toJson() => {'type': 'working', 'pane': pane, 'busy': busy?.toJson()};
}

/// A watched pane's subagents and background processes, sent when either changes.
final class SubagentsMsg extends ServerMsg {
  const SubagentsMsg({required this.pane, required this.subagents, this.processes = Processes.none});

  final String pane;
  final Subagents subagents;
  final Processes processes;

  @override
  Map<String, Object?> toJson() => {
        'type': 'subagents',
        'pane': pane,
        'subagents': subagents.toJson(),
        if (processes.live > 0) 'processes': processes.toJson(),
      };
}

final class RefusedMsg extends ServerMsg {
  const RefusedMsg(this.reason);

  final String reason;

  @override
  Map<String, Object?> toJson() => {'type': 'refused', 'reason': reason};
}

/// [bytes] of upload [name] are on the host.
final class ReceivedMsg extends ServerMsg {
  const ReceivedMsg({required this.name, required this.bytes});

  final String name;
  final int bytes;

  @override
  Map<String, Object?> toJson() => {'type': 'received', 'name': name, 'bytes': bytes};
}

/// One chunk of the preview of media [id], a JPEG: [data] (base64) starts at
/// [offset], and [last] closes it. [width] and [height] are the full frame's;
/// [seconds] is a video's length.
final class PreviewMsg extends ServerMsg {
  const PreviewMsg({
    required this.id,
    required this.width,
    required this.height,
    required this.offset,
    required this.data,
    required this.last,
    this.seconds,
  });

  final String id;
  final int width;
  final int height;
  final int? seconds;
  final int offset;
  final String data;
  final bool last;

  @override
  Map<String, Object?> toJson() => {
        'type': 'preview',
        'id': id,
        'width': width,
        'height': height,
        if (seconds != null) 'seconds': seconds,
        'offset': offset,
        'data': data,
        'last': last,
      };
}

/// The host has no preview for [id]: it does not know it or cannot read it.
final class PreviewFailedMsg extends ServerMsg {
  const PreviewFailedMsg({required this.id, required this.reason});

  final String id;
  final String reason;

  @override
  Map<String, Object?> toJson() => {'type': 'preview_failed', 'id': id, 'reason': reason};
}

final class UploadFailedMsg extends ServerMsg {
  const UploadFailedMsg({required this.name, required this.reason});

  final String name;
  final String reason;

  @override
  Map<String, Object?> toJson() => {'type': 'upload_failed', 'name': name, 'reason': reason};
}

/// A message to a worker and whether its goal's lead has heard of it: sent
/// when the message went through and on each change, and the recent ones after
/// the fleet on connect. A later one with the same id replaces it.
final class LeadNoticeMsg extends ServerMsg {
  const LeadNoticeMsg(this.notice);

  final LeadNotice notice;

  @override
  Map<String, Object?> toJson() => {'type': 'lead_notice', ...notice.toJson()};
}

/// The `Send` with [request] did not reach the agent in [pane].
final class SendFailedMsg extends ServerMsg {
  const SendFailedMsg({required this.pane, required this.request, required this.reason});

  final String pane;
  final int request;
  final String reason;

  @override
  Map<String, Object?> toJson() => {'type': 'send_failed', 'pane': pane, 'request': request, 'reason': reason};
}

/// The agent of a `Start` runs in [pane]; the `Fleet` holding it came first.
final class StartedMsg extends ServerMsg {
  const StartedMsg({required this.request, required this.pane});

  final int request;
  final String pane;

  @override
  Map<String, Object?> toJson() => {'type': 'started', 'request': request, 'pane': pane};
}

final class StartFailedMsg extends ServerMsg {
  const StartFailedMsg({required this.request, required this.reason});

  final int request;

  /// The host's own words, shown under the launcher list as a code tile.
  final String reason;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'start_failed', 'request': request, 'reason': reason};
}

/// The pane of a `Terminate` is closed; the `Fleet` without it came first.
final class TerminatedMsg extends ServerMsg {
  const TerminatedMsg({required this.request, required this.pane});

  final int request;
  final String pane;

  @override
  Map<String, Object?> toJson() => {'type': 'terminated', 'request': request, 'pane': pane};
}

final class TerminateFailedMsg extends ServerMsg {
  const TerminateFailedMsg({required this.request, required this.reason});

  final int request;

  /// The host's own words, shown in the agent peek as a code tile.
  final String reason;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'terminate_failed', 'request': request, 'reason': reason};
}

/// The workspace of a `CreateWorkspace` exists; the `Fleet` holding it came first.
final class WorkspaceCreatedMsg extends ServerMsg {
  const WorkspaceCreatedMsg({required this.request, required this.workspace});

  final int request;
  final String workspace;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'workspace_created', 'request': request, 'workspace': workspace};
}

final class CreateWorkspaceFailedMsg extends ServerMsg {
  const CreateWorkspaceFailedMsg({required this.request, required this.reason});

  final int request;

  /// The host's own words, shown under the form as a code tile.
  final String reason;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'create_workspace_failed', 'request': request, 'reason': reason};
}

/// The worktree of a `CreateWorktree` exists as [workspace]; the `Fleet`
/// holding it came first. With an agent asked for, it runs in [pane], or
/// [startFailed] says why not and the worktree keeps its shell.
final class WorktreeCreatedMsg extends ServerMsg {
  const WorktreeCreatedMsg({required this.request, required this.workspace, this.pane, this.startFailed});

  final int request;
  final String workspace;
  final String? pane;
  final String? startFailed;

  @override
  Map<String, Object?> toJson() => {
        'type': 'worktree_created',
        'request': request,
        'workspace': workspace,
        if (pane != null) 'pane': pane,
        if (startFailed != null) 'start_failed': startFailed,
      };
}

/// No worktree was made; [reason] is the host's or git's own words.
final class CreateWorktreeFailedMsg extends ServerMsg {
  const CreateWorktreeFailedMsg({required this.request, required this.reason});

  final int request;
  final String reason;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'create_worktree_failed', 'request': request, 'reason': reason};
}

/// One running herdr session on the host, counted the way Home counts its own.
final class SessionSummary {
  const SessionSummary({
    required this.name,
    required this.workspaces,
    required this.agents,
    required this.blocked,
  });

  factory SessionSummary.fromJson(Map<String, Object?> m) => SessionSummary(
        name: jsonStr(m, 'name'),
        workspaces: jsonInt(m, 'workspaces'),
        agents: jsonInt(m, 'agents'),
        blocked: jsonInt(m, 'blocked'),
      );

  final String name;
  final int workspaces;
  final int agents;

  /// Agents waiting on a question.
  final int blocked;

  Map<String, Object?> toJson() => {
        'name': name,
        'workspaces': workspaces,
        'agents': agents,
        'blocked': blocked,
      };
}

/// The host's running herdr sessions, by name.
final class SessionsMsg extends ServerMsg {
  const SessionsMsg(this.sessions);

  final List<SessionSummary> sessions;

  @override
  Map<String, Object?> toJson() => {
        'type': 'sessions',
        'sessions': sessions.map((s) => s.toJson()).toList(growable: false),
      };
}

/// Everything a harness accepts after a `/`, built-in commands first.
final class CommandsMsg extends ServerMsg {
  const CommandsMsg({required this.harness, required this.commands});

  final Harness harness;
  final List<SlashCommand> commands;

  @override
  Map<String, Object?> toJson() => {
        'type': 'commands',
        'harness': harness.toJson(),
        'commands': commands.map((c) => c.toJson()).toList(growable: false),
      };
}

final class CloseWorkspaceMsg extends ClientMsg {
  const CloseWorkspaceMsg({required this.request, required this.workspace});

  final int request;
  final String workspace;

  @override
  Map<String, Object?> toJson() => {'type': 'close_workspace', 'request': request, 'workspace': workspace};
}

final class WorkspaceClosedMsg extends ServerMsg {
  const WorkspaceClosedMsg({required this.request, required this.workspace});

  final int request;
  final String workspace;

  @override
  Map<String, Object?> toJson() => {'type': 'workspace_closed', 'request': request, 'workspace': workspace};
}

final class CloseWorkspaceFailedMsg extends ServerMsg {
  const CloseWorkspaceFailedMsg({required this.request, required this.reason});

  final int request;

  /// The host's own words, shown in the workspace menu as a code tile.
  final String reason;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'close_workspace_failed', 'request': request, 'reason': reason};
}

/// A watched channel's log (decision BG). [from] is the index of the first
/// entry in this batch; a batch starting at 0 replaces everything the client
/// had, and a later one replaces from [from] on (a task line changes in place).
final class ChannelMsg extends ServerMsg {
  const ChannelMsg({required this.channel, required this.from, required this.entries, this.start = false});

  final String channel;
  final int from;
  final List<ChannelEntry> entries;

  /// A batch from 0 that begins at the channel's first message (decision BN).
  final bool start;

  @override
  Map<String, Object?> toJson() => {
        'type': 'channel',
        'channel': channel,
        'from': from,
        'entries': entries.map((e) => e.toJson()).toList(growable: false),
        if (start) 'start': true,
      };
}

/// The page of [channel]'s log before message [before], oldest first; with
/// [start] it begins at the channel's first message (decision BN).
final class ChannelOlderMsg extends ServerMsg {
  const ChannelOlderMsg({required this.channel, required this.before, required this.entries, this.start = false});

  final String channel;
  final String before;
  final List<ChannelEntry> entries;
  final bool start;

  @override
  Map<String, Object?> toJson() => {
        'type': 'channel_older',
        'channel': channel,
        'before': before,
        'entries': entries.map((e) => e.toJson()).toList(growable: false),
        if (start) 'start': true,
      };
}

/// The page before [before] could not be read.
final class ChannelOlderFailedMsg extends ServerMsg {
  const ChannelOlderFailedMsg({required this.channel, required this.before, required this.reason});

  final String channel;
  final String before;
  final String reason;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'channel_older_failed', 'channel': channel, 'before': before, 'reason': reason};
}

/// The channel could not be watched: no board, or the board is not answering.
final class ChannelFailedMsg extends ServerMsg {
  const ChannelFailedMsg({required this.channel, required this.reason});

  final String channel;
  final String reason;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'channel_failed', 'channel': channel, 'reason': reason};
}

/// The `Post` with [request] is on the board as message [id].
final class PostedMsg extends ServerMsg {
  const PostedMsg({required this.request, required this.id});

  final int request;
  final String id;

  @override
  Map<String, Object?> toJson() => {'type': 'posted', 'request': request, 'id': id};
}

final class PostFailedMsg extends ServerMsg {
  const PostFailedMsg({required this.request, required this.reason});

  final int request;

  /// The board's own words, shown where a failed send shows.
  final String reason;

  @override
  Map<String, Object?> toJson() => {'type': 'post_failed', 'request': request, 'reason': reason};
}

/// The hold of a `Resume` is lifted.
final class ResumedMsg extends ServerMsg {
  const ResumedMsg(this.request);

  final int request;

  @override
  Map<String, Object?> toJson() => {'type': 'resumed', 'request': request};
}

final class ResumeFailedMsg extends ServerMsg {
  const ResumeFailedMsg({required this.request, required this.reason});

  final int request;
  final String reason;

  @override
  Map<String, Object?> toJson() => {'type': 'resume_failed', 'request': request, 'reason': reason};
}

/// The goal of a `CloseGoal` is canceled; its line in the log follows.
final class GoalClosedMsg extends ServerMsg {
  const GoalClosedMsg(this.request);

  final int request;

  @override
  Map<String, Object?> toJson() => {'type': 'goal_closed', 'request': request};
}

final class CloseGoalFailedMsg extends ServerMsg {
  const CloseGoalFailedMsg({required this.request, required this.reason});

  final int request;
  final String reason;

  @override
  Map<String, Object?> toJson() => {'type': 'close_goal_failed', 'request': request, 'reason': reason};
}

/// What each role of [channel] starts on from its next goal.
final class ChannelSettingsMsg extends ServerMsg {
  const ChannelSettingsMsg({required this.channel, required this.lead, required this.workers});

  final String channel;
  final RoleSetting lead;
  final RoleSetting workers;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'channel_settings', 'channel': channel, 'lead': lead.toJson(), 'workers': workers.toJson()};
}

final class ChannelSettingsSetMsg extends ServerMsg {
  const ChannelSettingsSetMsg(this.request);

  final int request;

  @override
  Map<String, Object?> toJson() => {'type': 'channel_settings_set', 'request': request};
}

final class SetChannelSettingsFailedMsg extends ServerMsg {
  const SetChannelSettingsFailedMsg({required this.request, required this.reason});

  final int request;
  final String reason;

  @override
  Map<String, Object?> toJson() =>
      {'type': 'set_channel_settings_failed', 'request': request, 'reason': reason};
}

/// The models [harness] offers, and the reasoning efforts it takes beside
/// them (null when it takes none). With [failed], the harness's own list
/// could not be read (the reason), and [models] is the host file's.
final class ModelsMsg extends ServerMsg {
  const ModelsMsg({required this.harness, required this.models, this.efforts, this.failed});

  final String harness;
  final List<HarnessModel> models;
  final Efforts? efforts;
  final String? failed;

  @override
  Map<String, Object?> toJson() => {
        'type': 'models',
        'harness': harness,
        'models': [for (final m in models) m.toJson()],
        if (efforts case final efforts?) 'efforts': efforts.toJson(),
        'failed': ?failed,
      };
}

/// What may reach the phone while the app is closed (decision AL), one switch each.
enum NotifyKind {
  approvals,
  questions,
  secrets,
  failed,

  /// A task or goal an agent holds for you in a channel (goal #1488's redraw).
  holds,

  /// A goal its lead completed (goal #17042).
  done;

  static NotifyKind fromJson(Object? v) =>
      tryFromJson(v) ?? (throw FormatException('unknown notify kind: $v'));

  /// The kind [v] names, or null when this build knows no such kind.
  static NotifyKind? tryFromJson(Object? v) {
    for (final kind in values) {
      if (kind.name == v) return kind;
    }
    return null;
  }
}

enum PushPlatform {
  android,
  ios,

  /// Delivered over the gateway link while the app has it open; never sent
  /// through a push service.
  desktop;

  static PushPlatform fromJson(Object? v) => switch (v) {
        'android' => android,
        'ios' => ios,
        'desktop' => desktop,
        _ => throw FormatException('unknown push platform: $v'),
      };
}

/// This phone's notification setup as the host stores it, keyed by [key].
final class PushRegistration {
  const PushRegistration({
    required this.platform,
    required this.token,
    required this.key,
    required this.device,
    required this.kinds,
  });

  factory PushRegistration.fromJson(Map<String, Object?> m) => PushRegistration(
        platform: PushPlatform.fromJson(m['platform']),
        token: jsonStr(m, 'token'),
        key: jsonStr(m, 'key'),
        device: jsonStr(m, 'device'),
        kinds: jsonList(m, 'kinds').map(NotifyKind.fromJson).toList(growable: false),
      );

  final PushPlatform platform;

  /// The FCM registration token, or the APNs device token in hex.
  final String token;

  /// The phone's X25519 public key for notifications, base64 of the raw 32 bytes.
  final String key;

  /// This phone's osewa public key, base64: the line of the host's devices file
  /// the registration belongs to, which takes it away when the phone is unpaired.
  final String device;
  final List<NotifyKind> kinds;

  Map<String, Object?> toJson() => {
        'platform': platform.name,
        'token': token,
        'key': key,
        'device': device,
        'kinds': kinds.map((k) => k.name).toList(growable: false),
      };
}

final class RegisterPushMsg extends ClientMsg {
  const RegisterPushMsg({required this.request, required this.push});

  final int request;
  final PushRegistration push;

  @override
  Map<String, Object?> toJson() => {'type': 'register_push', 'request': request, 'push': push.toJson()};
}

final class UnregisterPushMsg extends ClientMsg {
  const UnregisterPushMsg({required this.request, required this.key});

  final int request;
  final String key;

  @override
  Map<String, Object?> toJson() => {'type': 'unregister_push', 'request': request, 'key': key};
}

/// A watched channel's canvas, whole.
final class CanvasMsg extends ServerMsg {
  const CanvasMsg({required this.channel, required this.canvas});

  final String channel;
  final WorkspaceCanvas canvas;

  @override
  Map<String, Object?> toJson() => {'type': 'canvas', 'channel': channel, 'canvas': canvas.toJson()};
}

/// A canvas request is on the board; [id] is the note or thought it made.
final class CanvasActedMsg extends ServerMsg {
  const CanvasActedMsg({required this.request, this.id});

  final int request;
  final String? id;

  @override
  Map<String, Object?> toJson() => {'type': 'canvas_acted', 'request': request, 'id': ?id};
}

final class CanvasActFailedMsg extends ServerMsg {
  const CanvasActFailedMsg({required this.request, required this.reason});

  final int request;
  final String reason;

  @override
  Map<String, Object?> toJson() => {'type': 'canvas_act_failed', 'request': request, 'reason': reason};
}

/// A sealed note for this desktop, in place of a push service.
final class PushMsg extends ServerMsg {
  const PushMsg(this.envelope);

  final PushEnvelope envelope;

  @override
  Map<String, Object?> toJson() => {'type': 'push', 'envelope': envelope.toJson()};
}

final class PushRegisteredMsg extends ServerMsg {
  const PushRegisteredMsg(this.request);

  final int request;

  @override
  Map<String, Object?> toJson() => {'type': 'push_registered', 'request': request};
}

final class PushFailedMsg extends ServerMsg {
  const PushFailedMsg({required this.request, required this.reason});

  final int request;
  final String reason;

  @override
  Map<String, Object?> toJson() => {'type': 'push_failed', 'request': request, 'reason': reason};
}

/// The plaintext of one notification, opened from a [PushEnvelope].
sealed class PushNote {
  const PushNote();

  factory PushNote.fromJson(Map<String, Object?> m) => switch (jsonStr(m, 'note')) {
        'asked' => AskedNote(
            host: jsonStr(m, 'host'),
            session: jsonStr(m, 'session'),
            at: jsonInt(m, 'at'),
            harness: Harness.fromJson(jsonMap(m, 'harness')),
            agent: jsonStr(m, 'agent'),
            place: jsonStr(m, 'place'),
            question: Question.fromJson(jsonMap(m, 'question')),
          ),
        'resolved' => ResolvedNote(
            host: jsonStr(m, 'host'),
            session: jsonStr(m, 'session'),
            at: jsonInt(m, 'at'),
            pane: jsonStr(m, 'pane'),
            episode: jsonInt(m, 'episode'),
          ),
        'failed' => FailedNote(
            host: jsonStr(m, 'host'),
            session: jsonStr(m, 'session'),
            at: jsonInt(m, 'at'),
            harness: Harness.fromJson(jsonMap(m, 'harness')),
            agent: jsonStr(m, 'agent'),
            place: jsonStr(m, 'place'),
            pane: jsonStr(m, 'pane'),
            text: jsonOptStr(m, 'text'),
          ),
        'held' => HeldNote(
            host: jsonStr(m, 'host'),
            session: jsonStr(m, 'session'),
            at: jsonInt(m, 'at'),
            channel: jsonStr(m, 'channel'),
            task: jsonStr(m, 'task'),
            goal: m['goal'] == true,
            harness: Harness.fromJson(jsonMap(m, 'harness')),
            agent: jsonStr(m, 'agent'),
            place: jsonStr(m, 'place'),
            text: jsonStr(m, 'text'),
          ),
        'hold_lifted' => HoldLiftedNote(
            host: jsonStr(m, 'host'),
            session: jsonStr(m, 'session'),
            at: jsonInt(m, 'at'),
            channel: jsonStr(m, 'channel'),
            task: jsonStr(m, 'task'),
          ),
        'goal_failed' => GoalFailedNote(
            host: jsonStr(m, 'host'),
            session: jsonStr(m, 'session'),
            at: jsonInt(m, 'at'),
            channel: jsonStr(m, 'channel'),
            goal: jsonStr(m, 'goal'),
            agent: jsonOptStr(m, 'agent'),
            place: jsonStr(m, 'place'),
            reason: jsonOptStr(m, 'reason'),
          ),
        'goal_done' => GoalDoneNote(
            host: jsonStr(m, 'host'),
            session: jsonStr(m, 'session'),
            at: jsonInt(m, 'at'),
            channel: jsonStr(m, 'channel'),
            goal: jsonStr(m, 'goal'),
            agent: jsonOptStr(m, 'agent'),
            place: jsonStr(m, 'place'),
            result: jsonOptStr(m, 'result'),
          ),
        final note => throw FormatException('unknown push note: $note'),
      };

  /// The host the note came from, and the herdr session its pane is in: a
  /// phone paired with several hosts sees the same pane ids on each.
  String get host;
  String get session;

  /// When the host sealed it, in Unix seconds.
  int get at;

  Map<String, Object?> toJson();
}

/// An agent waits on you; [agent] and [place] are the app's names (`claude 01`, `screens › tab 1`).
final class AskedNote extends PushNote {
  const AskedNote({
    required this.host,
    required this.session,
    required this.at,
    required this.harness,
    required this.agent,
    required this.place,
    required this.question,
  });

  @override
  final String host;
  @override
  final String session;
  @override
  final int at;
  final Harness harness;
  final String agent;
  final String place;
  final Question question;

  @override
  Map<String, Object?> toJson() => {
        'note': 'asked',
        'host': host,
        'session': session,
        'at': at,
        'harness': harness.toJson(),
        'agent': agent,
        'place': place,
        'question': question.toJson(),
      };
}

/// The episode was answered anywhere, or moved on: its notification goes.
final class ResolvedNote extends PushNote {
  const ResolvedNote({
    required this.host,
    required this.session,
    required this.at,
    required this.pane,
    required this.episode,
  });

  @override
  final String host;
  @override
  final String session;
  @override
  final int at;
  final String pane;
  final int episode;

  @override
  Map<String, Object?> toJson() =>
      {'note': 'resolved', 'host': host, 'session': session, 'at': at, 'pane': pane, 'episode': episode};
}

final class FailedNote extends PushNote {
  const FailedNote({
    required this.host,
    required this.session,
    required this.at,
    required this.harness,
    required this.agent,
    required this.place,
    required this.pane,
    required this.text,
  });

  @override
  final String host;
  @override
  final String session;
  @override
  final int at;
  final Harness harness;
  final String agent;
  final String place;
  final String pane;

  /// The harness's reason, when it gave one.
  final String? text;

  @override
  Map<String, Object?> toJson() => {
        'note': 'failed',
        'host': host,
        'session': session,
        'at': at,
        'harness': harness.toJson(),
        'agent': agent,
        'place': place,
        'pane': pane,
        'text': text,
      };
}

/// An agent put a task (or, with [goal], a goal) on hold for you in [channel]:
/// [agent] is its board profile, [place] `<workspace> › #6`, [text] the question.
final class HeldNote extends PushNote {
  const HeldNote({
    required this.host,
    required this.session,
    required this.at,
    required this.channel,
    required this.task,
    required this.goal,
    required this.harness,
    required this.agent,
    required this.place,
    required this.text,
  });

  @override
  final String host;
  @override
  final String session;
  @override
  final int at;
  final String channel;
  final String task;
  final bool goal;
  final Harness harness;
  final String agent;
  final String place;
  final String text;

  @override
  Map<String, Object?> toJson() => {
        'note': 'held',
        'host': host,
        'session': session,
        'at': at,
        'channel': channel,
        'task': task,
        if (goal) 'goal': true,
        'harness': harness.toJson(),
        'agent': agent,
        'place': place,
        'text': text,
      };
}

/// That hold was lifted anywhere, or its task moved on: its notification goes.
final class HoldLiftedNote extends PushNote {
  const HoldLiftedNote({
    required this.host,
    required this.session,
    required this.at,
    required this.channel,
    required this.task,
  });

  @override
  final String host;
  @override
  final String session;
  @override
  final int at;
  final String channel;
  final String task;

  @override
  Map<String, Object?> toJson() =>
      {'note': 'hold_lifted', 'host': host, 'session': session, 'at': at, 'channel': channel, 'task': task};
}

/// A goal failed, or its lead did not start; [reason] is the board's, [agent]
/// its lead's profile when it had one, [place] `<workspace> › #30`.
final class GoalFailedNote extends PushNote {
  const GoalFailedNote({
    required this.host,
    required this.session,
    required this.at,
    required this.channel,
    required this.goal,
    required this.agent,
    required this.place,
    required this.reason,
  });

  @override
  final String host;
  @override
  final String session;
  @override
  final int at;
  final String channel;
  final String goal;
  final String? agent;
  final String place;
  final String? reason;

  @override
  Map<String, Object?> toJson() => {
        'note': 'goal_failed',
        'host': host,
        'session': session,
        'at': at,
        'channel': channel,
        'goal': goal,
        'agent': ?agent,
        'place': place,
        'reason': reason,
      };
}

/// A goal its lead completed, or that settled by itself; [result] is the
/// board's, [agent] and [place] as [GoalFailedNote]'s.
final class GoalDoneNote extends PushNote {
  const GoalDoneNote({
    required this.host,
    required this.session,
    required this.at,
    required this.channel,
    required this.goal,
    required this.agent,
    required this.place,
    required this.result,
  });

  @override
  final String host;
  @override
  final String session;
  @override
  final int at;
  final String channel;
  final String goal;
  final String? agent;
  final String place;
  final String? result;

  @override
  Map<String, Object?> toJson() => {
        'note': 'goal_done',
        'host': host,
        'session': session,
        'at': at,
        'channel': channel,
        'goal': goal,
        'agent': ?agent,
        'place': place,
        'result': result,
      };
}

/// A [PushNote] sealed to this phone's notification key; see `PushEnvelope` in at-proto
/// for the construction (X25519, HKDF-SHA256, ChaCha20-Poly1305).
final class PushEnvelope {
  const PushEnvelope({required this.v, required this.epk, required this.nonce, required this.ct});

  factory PushEnvelope.fromJson(Map<String, Object?> m) =>
      PushEnvelope(v: jsonInt(m, 'v'), epk: jsonStr(m, 'epk'), nonce: jsonStr(m, 'nonce'), ct: jsonStr(m, 'ct'));

  final int v;
  final String epk;
  final String nonce;
  final String ct;

  Map<String, Object?> toJson() => {'v': v, 'epk': epk, 'nonce': nonce, 'ct': ct};
}

const pushVersion = 1;
const pushInfo = 'redil push v1';
