/// What a workspace shows (decisions CH, CN): its agents, and its goals
/// grouped by what they ask of you. Read from the channel's log, which holds
/// this phone's pending changes and the finished goals, and the fleet's
/// summary of the open ones, which is there before the log and reaches past
/// its oldest page.
library;

import '../proto/messages.dart';
import 'app_state.dart';
import 'derive.dart';

enum GoalRowState {
  needsYou('needs you'),
  working('working'),
  finished('finished'),
  failed('failed'),
  canceled('canceled');

  const GoalRowState(this.word);

  final String word;
}

/// A goal as its row draws it.
final class GoalRowData {
  const GoalRowData({
    required this.id,
    required this.title,
    required this.state,
    this.lead,
    this.done = 0,
    this.tasks = 0,
    this.question,
    this.result,
    this.note,
    this.unread = 0,
  });

  GoalRowData withUnread(int unread) => unread == this.unread
      ? this
      : GoalRowData(
          id: id,
          title: title,
          state: state,
          lead: lead,
          done: done,
          tasks: tasks,
          question: question,
          result: result,
          note: note,
          unread: unread,
        );

  /// The goal's number, without `#`.
  final String id;
  final String title;
  final GoalRowState state;
  final String? lead;
  final int done;
  final int tasks;

  /// The oldest question waiting in it: who asks, and its first words.
  final ({String agent, String words})? question;

  /// How a finished goal ended.
  final String? result;

  /// Said in place of the line: a failed or stalled goal's own words.
  final String? note;

  /// Replies not opened yet (decision BK).
  final int unread;
}

/// `codex-2 asks · …`, `merged into main · 0d41b2e`, `starting · hermes-7`,
/// `1 of 4 tasks done · hermes-7`.
String goalRowLine(GoalRowData goal) {
  if (goal.question case final question?) return '${question.agent} asks · ${question.words}';
  if (goal.note case final note?) return note;
  if (goal.state == GoalRowState.finished) return goal.result ?? 'done';
  final lead = goal.lead;
  final head = goal.tasks == 0 ? 'starting' : '${goal.done} of ${goal.tasks} tasks done';
  return lead == null ? head : '$head · $lead';
}

/// A question waiting in a goal, and the task it holds.
typedef WaitingQuestion = ({String task, Author by, String text, int? at});

/// One goal of a workspace.
final class WorkspaceGoal {
  const WorkspaceGoal({
    required this.row,
    required this.open,
    this.lead,
    this.questions = const [],
    this.replies = const [],
    this.tasks = const [],
  });

  final GoalRowData row;

  /// Its tasks as the held log has them, in the board's order.
  final List<ChannelTask> tasks;

  /// When each reply an agent made in it was posted, in Unix seconds.
  final List<int> replies;

  /// Not done, failed or canceled; a stalled goal is open and reads failed.
  final bool open;

  /// Its lead while it is open.
  final Author? lead;

  /// What waits for you in it, oldest first (decision CK).
  final List<WaitingQuestion> questions;

  String get id => row.id;

  /// Its row, counting the replies since it was last open, in Unix seconds;
  /// null counts nothing as new (decision BK).
  GoalRowData rowSince(int? since) =>
      since == null ? row : row.withUnread(replies.where((at) => at > since).length);
}

final class WorkspaceModel {
  const WorkspaceModel({
    this.agents = const [],
    this.shells = 0,
    this.needsYou = const [],
    this.working = const [],
    this.finished = const [],
    this.leads = const {},
    this.led = false,
    this.loading = false,
  });

  /// The workspace's agents, needs you first.
  final List<Pane> agents;
  final int shells;

  /// Each group newest first.
  final List<WorkspaceGoal> needsYou;
  final List<WorkspaceGoal> working;
  final List<WorkspaceGoal> finished;

  /// The open goal each lead's pane leads.
  final Map<String, String> leads;

  /// A goal or a lead is there. Without either the workspace lists its agents
  /// and its first goal starts a lead (decision CN).
  final bool led;

  /// The log has not come and nothing else says what is in the workspace, so
  /// it must not read as having no lead yet.
  final bool loading;

  Iterable<WorkspaceGoal> get goals => needsYou.followedBy(working).followedBy(finished);
}

WorkspaceModel workspaceModel(AppState state, String workspaceId) {
  final workspace = state.workspaceById(workspaceId);
  if (workspace == null) return const WorkspaceModel();
  final summary = workspace.channel;
  final log = summary == null ? null : state.channelById(summary.id);
  final read = _ReadLog.of(log?.held ?? const []);
  final told = {for (final goal in summary?.goals ?? const <GoalSummary>[]) goal.id: goal};
  final goals = [
    for (final id in {...read.goals.keys, ...told.keys})
      _goal(state, read, id, read.goals[id], told[id]),
  ];
  List<WorkspaceGoal> group(bool Function(WorkspaceGoal) keep, int Function(WorkspaceGoal) at) =>
      goals.where(keep).toList()
        ..sort((a, b) {
          final byTime = at(b).compareTo(at(a));
          return byTime != 0 ? byTime : _rank(b.id).compareTo(_rank(a.id));
        });
  final needsYou = group((g) => g.open && g.row.state == GoalRowState.needsYou, (_) => 0);
  final working = group((g) => g.open && g.row.state != GoalRowState.needsYou, (_) => 0);
  final finished = group((g) => !g.open, (g) => read.goals[g.id]?.finishedAt ?? 0);
  final agents = agentsOf(workspace);
  final leadPane = agents.any((pane) => pane.member?.lead ?? false);
  final led = goals.isNotEmpty || leadPane;
  return WorkspaceModel(
    agents: agents,
    shells: shellCount(workspace),
    needsYou: needsYou,
    working: working,
    finished: finished,
    leads: {
      for (final goal in working.reversed.followedBy(needsYou.reversed))
        if (goal.lead case AgentAuthor(:final pane?)) pane: goal.id,
    },
    led: led,
    loading: summary != null && log == null && !led,
  );
}

/// The goal task [task] of a workspace belongs to, or the goal it is; null
/// for a task of no goal, and for one nothing held names yet.
String? goalOfTask(AppState state, String workspaceId, String task) {
  for (final goal in workspaceModel(state, workspaceId).goals) {
    if (goal.id == task || goal.questions.any((question) => question.task == task)) return goal.id;
  }
  final channel = state.channelOf(workspaceId)?.id;
  for (final entry in channel == null ? const <ChannelEntry>[] : state.channelById(channel)?.held ?? const <ChannelEntry>[]) {
    if (entry is ChannelTask && entry.id == task) return entry.goal;
  }
  return null;
}

int _rank(String id) => int.tryParse(id) ?? 0;

/// What the goals read from one log, found in one pass.
final class _ReadLog {
  _ReadLog._(this.goals, this.tasks, this.replies);

  factory _ReadLog.of(List<ChannelEntry> entries) {
    final goals = <String, ChannelGoal>{};
    final tasks = <String, List<ChannelTask>>{};
    final replies = <String, List<int>>{};
    for (final entry in entries) {
      switch (entry) {
        case ChannelGoal():
          goals[entry.id] = entry;
        case ChannelTask(goal: final goal?):
          (tasks[goal] ??= []).add(entry);
        case ChannelMessage(thread: final thread?, :final by) when by is! YouAuthor:
          (replies[thread] ??= []).add(entry.at);
        case ChannelTask() || ChannelMessage() || ChannelHost() || ChannelUnknown():
          break;
      }
    }
    return _ReadLog._(goals, tasks, replies);
  }

  final Map<String, ChannelGoal> goals;
  final Map<String, List<ChannelTask>> tasks;
  final Map<String, List<int>> replies;
}

WorkspaceGoal _goal(AppState state, _ReadLog read, String id, ChannelGoal? logged, GoalSummary? told) {
  final replies = read.replies[id] ?? const <int>[];
  final title = logged == null
      ? channelText(state, told?.title ?? '')
      : titleAndDetail(channelText(state, logged.text)).$1;
  final shown = title.isEmpty ? 'attached media' : title;
  if (logged != null && logged.isFinished) {
    final ending = goalResult(logged) ?? goalSaid(logged);
    return WorkspaceGoal(
      open: false,
      replies: replies,
      tasks: read.tasks[id] ?? const [],
      row: GoalRowData(
        id: id,
        title: shown,
        state: switch (logged.state) {
          TaskState.failed => GoalRowState.failed,
          TaskState.canceled => GoalRowState.canceled,
          _ => GoalRowState.finished,
        },
        result: ending,
        note: logged.state == TaskState.done ? null : ending,
      ),
    );
  }
  final tasks = read.tasks[id] ?? const <ChannelTask>[];
  // The holds this phone or the log already shows answered: the fleet's
  // summary may still list them.
  final answered = {
    if (logged?.hold?.answered ?? false) id,
    for (final task in tasks)
      if (task.hold?.answered ?? false) task.id,
  };
  final questions = told == null
      ? _logQuestions(logged, tasks)
      : [
          for (final q in told.questions)
            if (!answered.contains(q.task)) (task: q.task, by: q.by, text: q.text, at: q.at),
        ];
  final taskState = logged?.state ?? told?.state ?? TaskState.working;
  final lead = told?.lead ?? logged?.lead;
  final leadName = lead == null ? null : _asker(state, lead);
  final needsYou = questions.isNotEmpty || taskState == TaskState.blocked && answered.isEmpty;
  final stalled = !needsYou && (logged?.stalled ?? false);
  final oldest = questions.firstOrNull;
  return WorkspaceGoal(
    open: true,
    replies: replies,
    lead: lead,
    questions: questions,
    tasks: tasks,
    row: GoalRowData(
      id: id,
      title: shown,
      state: needsYou
          ? GoalRowState.needsYou
          : stalled
              ? GoalRowState.failed
              : GoalRowState.working,
      lead: leadName,
      done: told?.done ?? tasks.where((t) => t.state == TaskState.done).length,
      tasks: told?.tasks ?? logged?.tasks ?? 0,
      question: oldest == null
          ? null
          : (agent: _asker(state, oldest.by), words: titleAndDetail(channelText(state, oldest.text)).$1),
      note: stalled
          ? stalledLine(leadName ?? '')
          : logged != null && taskState == TaskState.waiting
              ? goalSaid(logged)
              : null,
    ),
  );
}

/// The questions the log shows waiting, oldest first; the host's rule for the
/// fleet's summary, for a goal it does not list yet.
List<WaitingQuestion> _logQuestions(ChannelGoal? goal, List<ChannelTask> tasks) {
  if (goal == null) return const [];
  final ask = goal.hardline;
  final parked = ask != null && ask.parked ? ask.task : null;
  final held = [
    if (goal.hold case final hold?) (task: goal.id, hold: hold),
    for (final task in tasks)
      if (task.hold case final hold?) (task: task.id, hold: hold),
  ];
  return [
    for (final (:task, :hold) in held)
      if (!hold.answered && task != parked) (task: task, by: hold.by, text: hold.text, at: hold.at),
  ]..sort((a, b) {
      final byTime = (a.at ?? 0).compareTo(b.at ?? 0);
      return byTime != 0 ? byTime : _rank(a.task).compareTo(_rank(b.task));
    });
}

String _asker(AppState state, Author author) {
  final name = authorName(state, author);
  return name.isEmpty ? 'an agent' : name;
}

/// The task [pane] holds for you or was started for, once its workspace's log
/// is on this phone to name it.
ChannelTask? paneTask(AppState state, Workspace workspace, Pane pane) {
  final id = pane.member?.hold ?? pane.member?.workerOf;
  final channel = workspace.channel?.id;
  if (id == null || channel == null) return null;
  return state.channelById(channel)?.held.whereType<ChannelTask>().where((task) => task.id == id).firstOrNull;
}

/// The hold of a task of no goal that [pane] waits on, once the workspace's
/// log is on this phone to say what it asks. No goal view asks it.
({String channel, ChannelTask task, Hold hold})? looseHold(AppState state, Workspace workspace, Pane pane) {
  final task = paneTask(state, workspace, pane);
  final channel = workspace.channel?.id;
  if (task == null || channel == null || task.goal != null || task.id != pane.member?.hold) return null;
  final hold = task.hold;
  return hold == null || hold.answered ? null : (channel: channel, task: task, hold: hold);
}
