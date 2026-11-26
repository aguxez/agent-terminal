/// Decision 71 (Open Design BT, revised): the goals' drop. Pulling the member strip down lists the
/// channel's goals by what they ask of you; inside a goal the same pull lists
/// that goal's tasks. This file holds what a row says and where it sits; the
/// widget that draws and moves it is `screens/goal_drop.dart`.
library;

import '../proto/messages.dart';
import 'app_state.dart';
import 'derive.dart';
import 'since_left.dart' show sinceLabel;

/// Where a row sits, in the order the drop lists them.
enum DropGroup {
  needsYou('needs you'),
  failed('failed'),
  newReplies('new replies'),
  working('working'),
  ready('ready'),
  waiting('waiting'),
  done('done');

  const DropGroup(this.word);

  final String word;

  /// What can go to the back of its group with a swipe left: the groups that
  /// ask something of you.
  bool get later => this == needsYou || this == failed || this == newReplies;
}

/// One goal, or one task of a goal, as the drop draws it.
final class DropRow {
  const DropRow({
    required this.id,
    required this.title,
    required this.state,
    required this.holder,
    required this.age,
    required this.line,
    required this.goal,
    this.fresh = 0,
  });

  /// The board's number, without the `#`.
  final String id;
  final String title;
  final TaskState state;

  /// Who holds it (or what it waits on); empty says nobody.
  final String holder;

  /// How long it has been at it, for the rows that ask something of you or work.
  final String age;

  /// What it needs or how far it got, on one line; empty says nothing.
  final String line;

  /// Whether the row is a goal; its thread is a goal's.
  final bool goal;

  /// Replies in its thread since you last opened it.
  final int fresh;

  DropRow withFresh(int fresh) => DropRow(
    id: id,
    title: title,
    state: state,
    holder: holder,
    age: age,
    line: line,
    goal: goal,
    fresh: fresh,
  );

  DropGroup get group => dropGroup(state, fresh);

  /// `needs you · codex 01 · 14 min`: the state's word, who holds it, how many
  /// replies are new and how long it has been at it.
  String get meta => [
    taskWord(state),
    holder,
    if (fresh > 0) '$fresh new',
    age,
  ].where((p) => p.isNotEmpty).join(' · ');

  String get label => '#$id $title, $meta${line.isEmpty ? '' : ', $line'}';
}

/// What the drop reads from one log, found once per log: the goals, each
/// goal's tasks, the times of the replies in every thread that are not yours
/// and each task's last word.
final class DropIndex {
  DropIndex._(this.goals, this.tasks, this._replies, this._said);

  factory DropIndex.of(List<ChannelEntry> log) {
    final goals = <ChannelGoal>[];
    final tasks = <String, List<ChannelTask>>{};
    final replies = <String, List<int>>{};
    final said = <String, String>{};
    for (final entry in log) {
      switch (entry) {
        case ChannelGoal():
          goals.add(entry);
        case ChannelTask(goal: final goal?):
          (tasks[goal] ??= []).add(entry);
        case ChannelMessage(thread: final thread?, :final by)
            when by is! YouAuthor:
          (replies[thread] ??= []).add(entry.at);
          said[thread] = entry.text;
        case ChannelTask() ||
            ChannelMessage() ||
            ChannelHost() ||
            ChannelUnknown():
          break;
      }
    }
    return DropIndex._(goals, tasks, replies, said);
  }

  final List<ChannelGoal> goals;
  final Map<String, List<ChannelTask>> tasks;
  final Map<String, List<int>> _replies;
  final Map<String, String> _said;

  /// The replies in [thread] newer than [since] (Unix seconds).
  int newIn(String thread, int since) =>
      (_replies[thread] ?? const <int>[]).where((at) => at > since).length;

  String? lastWord(String thread) => _said[thread];
}

DropGroup dropGroup(TaskState state, int fresh) => switch (state) {
  TaskState.blocked => DropGroup.needsYou,
  TaskState.failed => DropGroup.failed,
  TaskState.canceled || TaskState.done => DropGroup.done,
  TaskState.working when fresh > 0 => DropGroup.newReplies,
  TaskState.working => DropGroup.working,
  TaskState.ready => DropGroup.ready,
  TaskState.waiting => DropGroup.waiting,
};

String _oneLine(String text) => text.trim().replaceAll(RegExp(r'\s+'), ' ');

/// The channel's goals, oldest first.
List<DropRow> goalRows(AppState state, DropIndex index) => [
  for (final goal in index.goals) _goalRow(state, index, goal),
];

/// [goal]'s tasks, in the order the board posted them.
List<DropRow> taskRows(
  AppState state,
  DropIndex index,
  String goal, {
  required DateTime now,
}) => [
  for (final task in index.tasks[goal] ?? const <ChannelTask>[])
    _taskRow(state, index, task, now),
];

/// [rows] with the replies each took since [since] told you (a thread's
/// last-open time in Unix seconds; null when it never was and the channel
/// was not left either).
List<DropRow> withFresh(
  List<DropRow> rows,
  DropIndex index,
  int? Function(String thread) since,
) => [
  for (final row in rows)
    row.withFresh(switch (since(row.id)) {
      final from? => index.newIn(row.id, from),
      null => 0,
    }),
];

DropRow _goalRow(AppState state, DropIndex index, ChannelGoal goal) {
  final (title, detail) = titleAndDetail(channelText(state, goal.text));
  final tasks = index.tasks[goal.id] ?? const <ChannelTask>[];
  final line = switch (goal.state) {
    TaskState.blocked => _heldLine(state, goal, tasks),
    TaskState.failed ||
    TaskState.done ||
    TaskState.canceled => goalResult(goal) ?? goalSaid(goal) ?? '',
    TaskState.waiting => 'waits for a free lead',
    TaskState.working || TaskState.ready =>
      goal.tasks > 0
          ? '${tasks.where((t) => t.state == TaskState.done).length} of ${goal.tasks} tasks done'
          : _oneLine(detail),
  };
  return DropRow(
    id: goal.id,
    title: title,
    state: goal.state,
    holder: goalHolder(state, goal),
    age: '',
    line: line,
    goal: true,
  );
}

/// The question a goal waits on: the held task's number and its question, or
/// the goal's own hold.
String _heldLine(AppState state, ChannelGoal goal, List<ChannelTask> tasks) {
  for (final task in tasks) {
    if (task.state == TaskState.blocked && task.hold != null) {
      return '#${task.id} · ${_oneLine(channelText(state, task.hold!.text))}';
    }
  }
  final hold = goal.hold;
  return hold == null ? '' : _oneLine(channelText(state, hold.text));
}

DropRow _taskRow(
  AppState state,
  DropIndex index,
  ChannelTask task,
  DateTime now,
) {
  final holder = task.state == TaskState.waiting
      ? (task.needs.isEmpty
            ? ''
            : 'on ${task.needs.map((n) => '#$n').join(' ')}')
      : taskHolder(state, task);
  final at = task.state == TaskState.failed
      ? task.finishedAt ?? task.at
      : task.at;
  final aged =
      task.state == TaskState.blocked ||
      task.state == TaskState.failed ||
      task.state == TaskState.working;
  final said = index.lastWord(task.id);
  final line = switch (task.state) {
    TaskState.blocked =>
      task.hold == null ? '' : _oneLine(channelText(state, task.hold!.text)),
    TaskState.failed || TaskState.done => task.result ?? '',
    TaskState.canceled => '',
    TaskState.working ||
    TaskState.ready ||
    TaskState.waiting => said == null ? '' : _oneLine(channelText(state, said)),
  };
  return DropRow(
    id: task.id,
    title: task.title,
    state: task.state,
    holder: holder,
    age: aged
        ? sinceLabel(
            now.difference(DateTime.fromMillisecondsSinceEpoch(at * 1000)),
          )
        : '',
    line: line,
    goal: false,
  );
}

/// A group of rows under its label.
final class DropSection {
  const DropSection(this.group, this.rows);

  final DropGroup group;
  final List<DropRow> rows;
}

/// [rows] by group, in the drop's order, a later row after the rest of its
/// group in the order it was sent later ([later], oldest first). Empty
/// groups are left out.
List<DropSection> dropSections(List<DropRow> rows, List<String> later) {
  int rank(DropRow row) => later.indexOf(row.id);
  return [
    for (final group in DropGroup.values)
      if ([
            for (final row in rows)
              if (row.group == group) row,
          ]
          case final inGroup when inGroup.isNotEmpty)
        DropSection(group, [
          for (final row in inGroup)
            if (rank(row) < 0) row,
          ...(inGroup.where((r) => rank(r) >= 0).toList()
            ..sort((a, b) => rank(a).compareTo(rank(b)))),
        ]),
  ];
}

/// How many rows ask something of you: the yellow dot on the strip's count.
int dropNeeds(List<DropRow> rows) =>
    rows.where((r) => r.group == DropGroup.needsYou).length;

/// `4 goals`, `1 task`: the strip's count.
String dropCount(int count, {required bool goals}) {
  final noun = goals ? 'goal' : 'task';
  return count == 1 ? '1 $noun' : '$count ${noun}s';
}
