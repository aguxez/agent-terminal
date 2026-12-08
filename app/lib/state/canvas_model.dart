/// What the workspace's canvas places (goal #8283; Open Design
/// `specs/canvas-handoff.md`): each open goal as a region with its lead and its
/// tasks, the agents no region draws, and what waits for you. Read once per
/// change of the fleet or the log, so building a region parses nothing.
library;

import '../proto/messages.dart';
import 'app_state.dart';
import 'canvas_acts.dart';
import 'derive.dart';
import 'workspace_goals.dart';

/// What a question takes for an answer.
sealed class AskKind {
  const AskKind();
}

/// The goal's hard-line question: allowed once, denied, or the line widened.
final class LineAsk extends AskKind {
  const LineAsk(this.goal, this.line, this.listed);

  final ChannelGoal goal;
  final HardLineAsk line;

  /// The question as the board lists it: its first line, where [line] has all
  /// of the agent's words.
  final String listed;
}

/// A board hold that is no hard line: it takes a resume or a reply.
final class HeldAsk extends AskKind {
  const HeldAsk(this.words);

  /// The agent's words, as the log writes them.
  final String words;
}

/// An agent's own prompt; null where its screen's question is not read yet.
final class PromptAsk extends AskKind {
  const PromptAsk(this.question);

  final Question? question;
}

/// One question that waits for you.
final class Ask {
  const Ask({required this.kind, required this.agent, this.channel, this.goal, this.task, this.pane, this.at});

  final AskKind kind;

  /// Who asks, by name.
  final String agent;
  final String? channel;

  /// The goal's number; null for an agent of no goal.
  final String? goal;

  /// The task held on the board; null for a prompt on no task.
  final ({String id, String title})? task;
  final Pane? pane;

  /// When it was asked, Unix seconds.
  final int? at;

  /// Tells one question from the next on the same task or pane.
  String get key => switch (kind) {
        PromptAsk(:final question) => 'prompt ${pane?.id} ${question?.episode}',
        LineAsk() || HeldAsk() => 'ask ${task?.id} $at',
      };
}

enum CanvasGoalState { needsYou, working, stalled }

enum CanvasTaskState {
  waiting('waiting'),
  working('working'),
  done('done'),
  failed('failed'),
  cut('cut');

  const CanvasTaskState(this.word);

  final String word;
}

/// A question as it sits on its task.
typedef CanvasQuestion = ({String by, String words});

final class CanvasTask {
  const CanvasTask({
    required this.id,
    required this.title,
    required this.state,
    this.holder,
    this.agent,
    this.question,
    this.said,
  });

  /// The board's number, without `#`.
  final String id;
  final String title;
  final CanvasTaskState state;

  /// Who holds it, or who did it.
  final String? holder;

  /// The holder's tile: only where it is first seen in its goal, while the
  /// task is open and the fleet holds the pane.
  final Pane? agent;
  final CanvasQuestion? question;

  /// What you answered while devbox was away, until it goes.
  final String? said;

  /// `#6 · waiting`.
  String get stamp => '#$id · ${state.word}';

  /// `codex 02 asks · #6`, `#9 · working · codex 02`,
  /// `#6 · waiting · you allowed · sends when back`.
  String get label {
    if (question case final question?) return '${question.by} asks · #$id';
    final who = holder;
    final last = said ?? (who == null || state == CanvasTaskState.waiting ? null : who);
    return last == null ? stamp : '$stamp · $last';
  }

  String get words => question?.words ?? title;
}

/// Above this many tasks, a goal's quiet done/waiting runs fold into one-line
/// summary rows on the canvas so active work stays in view.
const canvasFoldThreshold = 5;

enum CanvasTaskFoldKind {
  done('done'),
  waiting('waiting');

  const CanvasTaskFoldKind(this.word);

  final String word;
}

/// One row drawn inside a goal's region on the canvas: either a full task row
/// or a folded summary of quiet tasks that opens in a sheet.
sealed class CanvasRegionRow {
  const CanvasRegionRow();
}

final class CanvasTaskRow extends CanvasRegionRow {
  const CanvasTaskRow(this.task);

  final CanvasTask task;
}

final class CanvasFoldRow extends CanvasRegionRow {
  const CanvasFoldRow({required this.kind, required this.tasks});

  final CanvasTaskFoldKind kind;
  final List<CanvasTask> tasks;
}

/// How [tasks] are drawn inside a goal's canvas region: small goals draw every
/// task inline; larger goals fold quiet `done`/`cut` and `waiting` groups of
/// two or more into one-line rows while keeping active work inline.
List<CanvasRegionRow> canvasRegionRows(List<CanvasTask> tasks) {
  if (tasks.length <= canvasFoldThreshold) {
    return [for (final task in tasks) CanvasTaskRow(task)];
  }
  final done = <CanvasTask>[];
  final waiting = <CanvasTask>[];
  final active = <CanvasTask>[];
  for (final task in tasks) {
    if (task.question != null) {
      active.add(task);
    } else if (task.state == CanvasTaskState.done || task.state == CanvasTaskState.cut) {
      done.add(task);
    } else if (task.state == CanvasTaskState.waiting) {
      waiting.add(task);
    } else {
      active.add(task);
    }
  }
  final foldDone = done.length >= 2;
  final foldWaiting = waiting.length >= 2;
  if (!foldDone && !foldWaiting) {
    return [for (final task in tasks) CanvasTaskRow(task)];
  }
  return [
    if (foldDone) CanvasFoldRow(kind: CanvasTaskFoldKind.done, tasks: done) else for (final t in done) CanvasTaskRow(t),
    for (final t in active) CanvasTaskRow(t),
    if (foldWaiting)
      CanvasFoldRow(kind: CanvasTaskFoldKind.waiting, tasks: waiting)
    else
      for (final t in waiting) CanvasTaskRow(t),
  ];
}

/// Counts full task rows and folded summary rows for region sizing.
({int rows, int folds}) canvasRegionCounts(List<CanvasRegionRow> displayed) {
  var rows = 0;
  var folds = 0;
  for (final item in displayed) {
    switch (item) {
      case CanvasTaskRow():
        rows++;
      case CanvasFoldRow():
        folds++;
    }
  }
  return (rows: rows, folds: folds);
}

final class CanvasGoal {
  const CanvasGoal({
    required this.source,
    required this.state,
    required this.tasks,
    required this.line,
    this.lead,
    this.leadName,
    this.standing,
    this.sending = const [],
    this.refused,
    this.born,
  });

  /// What the canvas called it while it was on its way from this phone, so
  /// that it takes that region's place.
  final String? born;

  /// The goal as the workspace reads it: its row, replies and questions.
  final WorkspaceGoal source;
  final CanvasGoalState state;
  final List<CanvasTask> tasks;

  /// Its lead's one line.
  final String line;
  final Pane? lead;
  final String? leadName;

  /// Where the host says it stands with you; null before the canvas came.
  final GoalStanding? standing;

  /// Acts on it that wait for devbox to be back.
  final List<GoalAct> sending;

  /// Why the host did not take the last act on it.
  final ({GoalAct act, String reason})? refused;

  String get id => source.id;
  String get title => source.row.title;

  /// Questions on its tasks that still wait for you.
  int get asked => tasks.where((task) => task.question != null).length;

  /// `needs you · 2`, `working`, `stalled · nudge sends when back`.
  String get word {
    final now = switch (state) {
      CanvasGoalState.needsYou => asked == 0 ? 'needs you' : 'needs you · $asked',
      CanvasGoalState.working => 'working',
      CanvasGoalState.stalled => 'stalled',
    };
    return [now, for (final act in sending) '${actWord(act)} sends when back'].join(' · ');
  }

  /// The panes drawn as tiles in this region.
  Iterable<Pane> get agents => [?lead, for (final task in tasks) ?task.agent];

  /// Other goals linked to this one, oldest first.
  List<String> get links => standing?.links ?? const [];
}

/// How an act the host did not take reads (BR's refusal; Open Design
/// `specs/canvas-handoff.md`, Into the app).
String actRefusal(String goal, GoalAct act) => switch (act) {
      GoalAct.nudge => "// #$goal wasn't nudged",
      GoalAct.restart => "// #$goal wasn't restarted",
      GoalAct.park => "// #$goal wasn't parked",
      GoalAct.unpark => "// #$goal wasn't brought back",
      GoalAct.reviewed => "// #$goal wasn't marked reviewed",
      GoalAct.putAway => "// #$goal wasn't put away",
    };

/// An act on a goal in the words the canvas uses for one that waits.
String actWord(GoalAct act) => switch (act) {
      GoalAct.nudge => 'nudge',
      GoalAct.restart => 'restart',
      GoalAct.park => 'park',
      GoalAct.unpark => 'bring back',
      GoalAct.reviewed => 'reviewed',
      GoalAct.putAway => 'put away',
    };

/// A goal sent from this phone that the host does not show yet. It stands on
/// the canvas at once, as its own region.
final class StartingGoal {
  const StartingGoal({required this.post, required this.title, required this.line, required this.unsent});

  final PendingPost post;
  final String title;

  /// `// starting…`, `// starting · sends when back`, `// not sent · text kept`.
  final String line;

  /// It did not go: it offers another try and its own removal.
  final bool unsent;

  /// Its region's id, which no goal of the board can have.
  String get id => post.goalName;
}

String _startingLine(PendingPost post, Connection connection) {
  if (post.notSent(connection)) return '// not sent · text kept';
  return connection == Connection.live || post.acked ? '// starting…' : '// starting · sends when back';
}

final class CanvasModel {
  const CanvasModel({
    this.goals = const [],
    this.starting = const [],
    this.loose = const [],
    this.finished = const [],
    this.asks = const [],
  });

  /// The open goals that are not parked, what asks of you first.
  final List<CanvasGoal> goals;

  /// The goals on their way from this phone, oldest first.
  final List<StartingGoal> starting;

  /// The agents no region draws, needs you first.
  final List<Pane> loose;

  /// Goals that are over: off the canvas.
  final List<WorkspaceGoal> finished;

  /// What waits for an answer, on goals and on agents of none: the board's
  /// questions oldest first, then the prompts.
  final List<Ask> asks;

  CanvasGoal? goal(String id) => goals.where((goal) => goal.id == id).firstOrNull;

  /// Undirected pairs `(a, b)` of goals currently on the canvas that are
  /// linked, each pair listed once with `a` appearing before `b` in [goals].
  List<({String a, String b})> get links {
    final order = {for (final (i, goal) in goals.indexed) goal.id: i};
    final seen = <(String, String)>{};
    final out = <({String a, String b})>[];
    for (final goal in goals) {
      final i = order[goal.id]!;
      for (final other in goal.links) {
        final j = order[other];
        if (j == null || j == i) continue;
        final pair = i < j ? (goal.id, other) : (other, goal.id);
        if (seen.add(pair)) out.add((a: pair.$1, b: pair.$2));
      }
    }
    return out;
  }

  bool areLinked(String a, String b) =>
      (goal(a)?.links.contains(b) ?? false) || (goal(b)?.links.contains(a) ?? false);
}

CanvasModel canvasModel(AppState state, String workspaceId, WorkspaceModel workspace) {
  final channel = state.channelOf(workspaceId)?.id;
  final standings = {
    for (final standing in state.canvases[channel]?.goals ?? const <GoalStanding>[]) standing.id: standing,
  };
  final held = _Sending.of(state, channel);
  final refused = {
    for (final act in state.mutations.of<GoalActing>())
      if (act.channel == channel)
        if (act.failure case final reason?) act.goal: (act: act.act, reason: reason),
  };
  final (starting, born) = _onTheirWay(state, channel, workspace);
  final drawn = <String>{};
  // A parked goal is on the shelf: its region goes, and its agents with it.
  final away = <String>{};
  final goals = <CanvasGoal>[];
  for (final source in workspace.needsYou.followedBy(workspace.working)) {
    final standing = standings[source.id];
    if (standing?.parked != null) {
      away.addAll(_canvasGoal(state, source, held: held).agents.map((pane) => pane.id));
      continue;
    }
    final goal = _canvasGoal(
      state,
      source,
      standing: standing,
      held: held,
      refused: refused[source.id],
      born: born[source.id],
    );
    drawn.addAll(goal.agents.map((pane) => pane.id));
    goals.add(goal);
  }
  drawn.addAll(away);
  // What asks of you, then what went quiet, then the rest, each as listed.
  const rank = {CanvasGoalState.needsYou: 0, CanvasGoalState.stalled: 1, CanvasGoalState.working: 2};
  final placed = [
    for (final each in rank.keys) ...goals.where((goal) => goal.state == each),
  ];
  final loose = [for (final pane in workspace.agents) if (!drawn.contains(pane.id)) pane];
  return CanvasModel(
    goals: placed,
    starting: starting,
    loose: loose,
    finished: workspace.finished,
    asks: _asks(state, workspaceId, workspace, placed, held, away),
  );
}

/// The top-level posts of [channel] that are not goals yet, and the names this
/// phone gave the ones that are.
(List<StartingGoal>, Map<String, String>) _onTheirWay(AppState state, String? channel, WorkspaceModel workspace) {
  if (channel == null) return (const [], const {});
  final born = {
    for (final MapEntry(key: name, value: id) in state.canvasNames.entries)
      if (name.startsWith('g')) id: name,
  };
  final shown = {for (final goal in workspace.goals) goal.id};
  final log = state.channelById(channel)?.held ?? const <ChannelEntry>[];
  final starting = <StartingGoal>[];
  for (final post in state.pendingPosts(channel)) {
    if (post.thread != null) continue;
    final goal = post.postedId ?? post.goalAmong(log);
    if (goal != null && shown.contains(goal)) {
      born[goal] = post.goalName;
      continue;
    }
    final title = titleAndDetail(channelText(state, post.text)).$1;
    starting.add(StartingGoal(
      post: post,
      title: title.isEmpty ? 'attached media' : title,
      line: _startingLine(post, state.connection),
      unsent: post.notSent(state.connection),
    ));
  }
  return (starting, born);
}

/// What waits on the phone for devbox, by what it answers.
final class _Sending {
  const _Sending({this.tasks = const {}, this.prompts = const {}, this.goals = const {}});

  factory _Sending.of(AppState state, String? channel) {
    final tasks = <String, String>{};
    final prompts = <(String, int)>{};
    final goals = <String, List<GoalAct>>{};
    for (final held in state.mutations.of<Held>()) {
      switch (held.decision) {
        case HardLineDecision(channel: final of, :final task, :final answer, :final words) when of == channel:
          tasks[task] = answer != HardLineAnswer.deny
              ? 'allowed'
              : words.isEmpty
                  ? 'denied'
                  : 'steered';
        case LiftDecision(channel: final of, :final task, :final words) when of == channel:
          tasks[task] = words == null ? 'resumed' : 'steered';
        case PaneDecision(:final pane, :final episode):
          prompts.add((pane, episode));
        case HardLineDecision() || LiftDecision():
          break;
      }
    }
    for (final act in state.mutations.of<GoalActing>()) {
      if (act.channel == channel && act.unsent) (goals[act.goal] ??= []).add(act.act);
    }
    return _Sending(tasks: tasks, prompts: prompts, goals: goals);
  }

  /// The verb of each task's held answer.
  final Map<String, String> tasks;
  final Set<(String, int)> prompts;
  final Map<String, List<GoalAct>> goals;
}

List<Ask> _asks(
  AppState state,
  String workspaceId,
  WorkspaceModel model,
  List<CanvasGoal> goals,
  _Sending held,
  Set<String> away,
) {
  final workspace = state.workspaceById(workspaceId);
  final channel = workspace?.channel?.id;
  final log = channel == null ? null : state.channelById(channel);
  final logged = {
    for (final entry in log?.held ?? const <ChannelEntry>[])
      if (entry is ChannelGoal) entry.id: entry,
  };
  final board = <Ask>[];
  for (final goal in goals) {
    final of = logged[goal.id];
    for (final question in goal.source.questions) {
      if (held.tasks.containsKey(question.task)) continue;
      final line = of?.hardline;
      final title = question.task == goal.id
          ? goal.title
          : goal.source.tasks.where((task) => task.id == question.task).firstOrNull?.title;
      board.add(Ask(
        kind: of != null && line != null && line.task == question.task && !line.parked
            ? LineAsk(of, line, question.text)
            : HeldAsk(question.text),
        agent: _asker(state, question.by),
        channel: channel,
        goal: goal.id,
        task: (id: question.task, title: title == null ? '' : channelText(state, title)),
        pane: _paneOf(state, question.by),
        at: question.at,
      ));
    }
  }
  board.sort((a, b) => (a.at ?? 0).compareTo(b.at ?? 0));
  final onGoals = {for (final goal in goals) for (final q in goal.source.questions) q.task};
  // A hold answered here can be ahead of the fleet, which still draws its
  // holder waiting.
  final answered = {
    for (final entry in log?.held ?? const <ChannelEntry>[])
      if (entry case ChannelTask(:final id, :final hold?) || ChannelGoal(:final id, :final hold?) when hold.answered) id,
  };
  final prompts = <Ask>[];
  // An agent waiting on its own screen's prompt, or on a task of no goal.
  for (final pane in model.agents.where((pane) => !away.contains(pane.id))) {
    if (pane.shown != AgentStatus.blocked || onGoals.contains(pane.heldTask)) continue;
    final goal = goals.where((goal) => goal.agents.any((each) => each.id == pane.id)).firstOrNull;
    final question = state.questionFor(pane.id);
    if (question == null && answered.contains(pane.heldTask)) continue;
    final loose = question != null || workspace == null ? null : looseHold(state, workspace, pane);
    if (question != null && held.prompts.contains((pane.id, question.episode))) continue;
    if (loose != null && held.tasks.containsKey(loose.task.id)) continue;
    prompts.add(Ask(
      kind: loose == null ? PromptAsk(question) : HeldAsk(loose.hold.text),
      agent: agentName(state, pane),
      channel: channel,
      goal: goal?.id,
      task: loose == null ? null : (id: loose.task.id, title: channelText(state, loose.task.title)),
      pane: pane,
      at: loose?.hold.at,
    ));
  }
  return [...board, ...prompts];
}

String _asker(AppState state, Author author) {
  final name = authorName(state, author);
  return name.isEmpty ? 'an agent' : name;
}

String? _said(String? verb) => verb == null ? null : 'you $verb · sends when back';

Pane? _paneOf(AppState state, Author? author) =>
    author is AgentAuthor && author.pane != null ? state.paneById(author.pane!) : null;

CanvasGoal _canvasGoal(
  AppState state,
  WorkspaceGoal source, {
  required _Sending held,
  GoalStanding? standing,
  ({GoalAct act, String reason})? refused,
  String? born,
}) {
  final row = source.row;
  final waiting = source.questions.where((question) => !held.tasks.containsKey(question.task));
  // The host's word on stalled is the closer one: a lead waiting on Looks
  // right has not.
  final stalled = standing?.stalled ?? row.state == GoalRowState.failed;
  final goalState = row.state == GoalRowState.needsYou && (source.questions.isEmpty || waiting.isNotEmpty)
      ? CanvasGoalState.needsYou
      : stalled
          ? CanvasGoalState.stalled
          : CanvasGoalState.working;
  final lead = _paneOf(state, source.lead);
  final leadName = source.lead == null ? null : authorName(state, source.lead!);
  final questions = {for (final question in waiting) question.task: question};
  final seen = <String>{?lead?.id};
  CanvasQuestion asks(WaitingQuestion question) =>
      (by: authorName(state, question.by), words: titleAndDetail(channelText(state, question.text)).$1);
  CanvasTask logged(ChannelTask task) {
    final question = questions[task.id];
    final taskState = switch (task.state) {
      TaskState.done => CanvasTaskState.done,
      TaskState.failed => CanvasTaskState.failed,
      TaskState.canceled => CanvasTaskState.cut,
      TaskState.working => CanvasTaskState.working,
      TaskState.waiting || TaskState.ready || TaskState.blocked => CanvasTaskState.waiting,
    };
    final author = question?.by ?? task.holder;
    final open = task.state == TaskState.working || task.state == TaskState.blocked || question != null;
    final pane = open ? _paneOf(state, author) : null;
    return CanvasTask(
      id: task.id,
      title: channelText(state, task.title),
      state: taskState,
      holder: author == null ? null : authorName(state, author),
      agent: pane != null && seen.add(pane.id) ? pane : null,
      question: question == null ? null : asks(question),
      said: _said(held.tasks[task.id]),
    );
  }

  // A question the log does not hold a task for: the lead's own, on the goal,
  // or one on a task older than the pages read.
  CanvasTask unlogged(WaitingQuestion question) {
    final pane = _paneOf(state, question.by);
    return CanvasTask(
      id: question.task,
      title: row.title,
      state: CanvasTaskState.waiting,
      holder: authorName(state, question.by),
      agent: pane != null && seen.add(pane.id) ? pane : null,
      question: held.tasks.containsKey(question.task) ? null : asks(question),
      said: _said(held.tasks[question.task]),
    );
  }

  final inLog = {for (final task in source.tasks) task.id};
  final tasks = [
    for (final question in source.questions)
      if (!inLog.contains(question.task)) unlogged(question),
    for (final task in source.tasks) logged(task),
  ];
  final own = lead?.title.trim() ?? '';
  return CanvasGoal(
    source: source,
    state: goalState,
    tasks: tasks,
    lead: lead,
    leadName: leadName,
    standing: standing,
    born: born,
    sending: held.goals[row.id] ?? const [],
    refused: refused,
    line: row.note ??
        (own.isNotEmpty
            ? own
            : goalRowLine(GoalRowData(
                id: row.id,
                title: row.title,
                state: row.state,
                lead: leadName,
                done: row.done,
                tasks: row.tasks,
              ))),
  );
}
