/// A goal's conversation and tasks as its view draws them (decision CK), read
/// from the workspace's log.
library;

import '../proto/messages.dart';
import 'derive.dart';

/// One line of the conversation, oldest first.
sealed class GoalItem {
  const GoalItem({required this.key, required this.at});

  /// Names the line across rebuilds and pages.
  final String key;

  /// When it happened, in the board's Unix seconds.
  final int at;

  /// Whether it is yours, so it is never what is new since you left.
  bool get yours => false;
}

/// A message you wrote, the goal's own first.
final class GoalYours extends GoalItem {
  const GoalYours({
    required super.key,
    required super.at,
    required this.text,
    this.media = const [],
    this.answered = false,
  });

  final String text;
  final List<Media> media;

  /// It replied in a task whose question is answered.
  final bool answered;

  @override
  bool get yours => true;
}

/// One author's consecutive messages.
final class GoalRun extends GoalItem {
  const GoalRun({required super.key, required super.at, required this.by, required this.messages});

  final Author by;
  final List<ChannelMessage> messages;
}

/// Where a question was asked.
final class GoalAsked extends GoalItem {
  const GoalAsked({required super.key, required super.at, required this.task, required this.by, required this.waits});

  final String task;
  final Author by;

  /// It still waits for you, in the dock below.
  final bool waits;
}

/// A hard line you allowed or denied.
final class GoalAnswered extends GoalItem {
  const GoalAnswered({required super.key, required super.at, required this.task, required this.allowed});

  final String task;
  final bool allowed;

  @override
  bool get yours => true;
}

/// A message you typed to one of the goal's workers (decision CN).
final class GoalWrote extends GoalItem {
  const GoalWrote({required super.key, required super.at, required this.name, required this.words});

  final String name;
  final String words;

  @override
  bool get yours => true;
}

/// What the host wrote for a hard-line answer: whether it allowed, and the
/// words you added.
typedef HardReply = ({bool allowed, String words});

/// Reads the host's reply to a hard line; null for any other message.
HardReply? hardReply(String text) {
  if (text == 'denied') return (allowed: false, words: '');
  if (text.startsWith('denied: ')) return (allowed: false, words: text.substring('denied: '.length));
  if (!text.startsWith('allowed once: ') && !text.startsWith('widened for this goal: ')) return null;
  final cut = text.indexOf('\n');
  return (allowed: true, words: cut < 0 ? '' : text.substring(cut + 1).trim());
}

/// [goal]'s conversation: what you asked for, the messages in its thread, what
/// you said in its tasks, where each question was asked and answered, and what
/// you wrote to its workers. [entries] is `goalEntries(log, goal.id, writes:
/// true)`; [waiting] names the tasks whose question still waits.
List<GoalItem> goalConversation(ChannelGoal goal, List<ChannelEntry> entries, {required Set<String> waiting}) {
  final holds = <String, Hold>{
    goal.id: ?goal.hold,
    for (final entry in entries)
      if (entry case ChannelTask(:final id, :final hold?)) id: hold,
  };
  // Each line with what orders two of the same second: a question comes before
  // what answered it.
  final lines = <({int at, int rank, int seq, GoalItem item})>[];
  var seq = 0;
  void add(GoalItem item, {int rank = 1}) => lines.add((at: item.at, rank: rank, seq: seq++, item: item));

  void ask(String task, Hold hold, int fallback) => add(
        GoalAsked(key: 'ask $task', at: hold.at ?? fallback, task: task, by: hold.by, waits: waiting.contains(task)),
        rank: 0,
      );

  if (goal.hold case final hold?) ask(goal.id, hold, goal.at);
  final answers = <String, int>{};
  for (final entry in entries) {
    switch (entry) {
      case ChannelTask(:final id, :final hold?):
        ask(id, hold, entry.at);
      case ChannelMessage(:final thread, :final by):
        if (by is! YouAuthor) {
          if (thread == goal.id) add(GoalRun(key: 'message ${entry.id}', at: entry.at, by: by, messages: [entry]));
          continue;
        }
        final hold = thread == null ? null : holds[thread];
        final reply = hold == null ? null : hardReply(entry.text);
        if (thread != null && reply != null) {
          final nth = answers[thread] = (answers[thread] ?? 0) + 1;
          add(GoalAnswered(key: 'answer $thread $nth', at: entry.at, task: thread, allowed: reply.allowed));
          if (reply.words.isNotEmpty || entry.media.isNotEmpty) {
            add(GoalYours(key: 'message ${entry.id}', at: entry.at, text: reply.words, media: entry.media));
          }
        } else {
          add(GoalYours(
            key: 'message ${entry.id}',
            at: entry.at,
            text: entry.text,
            media: entry.media,
            answered: thread != goal.id && (hold?.answered ?? false),
          ));
        }
      case ChannelHost(did: HostWrote(:final name, :final words, :final task)):
        add(GoalWrote(key: 'wrote $task ${entry.at} $seq', at: entry.at, name: name, words: words));
      case ChannelTask() || ChannelGoal() || ChannelHost() || ChannelUnknown():
        break;
    }
  }
  lines.sort((a, b) {
    if (a.at != b.at) return a.at.compareTo(b.at);
    if (a.rank != b.rank) return a.rank.compareTo(b.rank);
    return a.seq.compareTo(b.seq);
  });
  final opening = goal.by is YouAuthor
      ? GoalYours(key: 'goal ${goal.id}', at: goal.at, text: goal.text, media: goal.media)
      : GoalRun(
          key: 'goal ${goal.id}',
          at: goal.at,
          by: goal.by,
          messages: [ChannelMessage(id: goal.id, by: goal.by, at: goal.at, text: goal.text, media: goal.media)],
        );
  return _runs([opening, for (final line in lines) line.item]);
}

/// [items] with each author's consecutive messages joined into one run.
List<GoalItem> _runs(List<GoalItem> items) {
  final out = <GoalItem>[];
  for (final item in items) {
    final last = out.isEmpty ? null : out.last;
    if (item is GoalRun && last is GoalRun && _author(item.by) == _author(last.by)) {
      out[out.length - 1] = GoalRun(key: last.key, at: last.at, by: last.by, messages: [...last.messages, ...item.messages]);
    } else {
      out.add(item);
    }
  }
  return out;
}

String _author(Author author) => switch (author) {
      YouAuthor() => 'you',
      AgentAuthor(:final pane, :final profile) => pane ?? 'agent:$profile',
      SomeoneAuthor(:final handle) => 'someone:$handle',
    };

/// Whether two authors are the same agent.
bool sameAuthor(Author a, Author b) => _author(a) == _author(b);

/// The first line new since [since] that is not yours (decision BK); null when
/// nothing is.
int? goalSince(List<GoalItem> items, int since) {
  final at = items.indexWhere((item) => !item.yours && item.at > since);
  return at < 0 ? null : at;
}

/// One thing said in a task, under its row.
typedef TaskNote = ({Author by, String text, List<Media> media});

/// One task of a goal's plan.
typedef GoalTask = ({ChannelTask task, List<TaskNote> notes});

/// The goal's tasks in the order the log holds them, each with what was said
/// in it: its description, then its question and messages in time order. A
/// question still waiting is in the dock, not here.
List<GoalTask> goalPlan(List<ChannelEntry> entries, {required Set<String> waiting}) {
  final said = <String, List<({int at, TaskNote note})>>{};
  for (final entry in entries) {
    if (entry case ChannelMessage(thread: final thread?)) {
      (said[thread] ??= []).add((at: entry.at, note: (by: entry.by, text: entry.text, media: entry.media)));
    }
  }
  return [
    for (final entry in entries)
      if (entry is ChannelTask)
        (
          task: entry,
          notes: [
            if (entry.detail.isNotEmpty) (by: entry.by, text: entry.detail, media: const <Media>[]),
            ...([
              ...?said[entry.id],
              if (entry.hold case final hold? when !waiting.contains(entry.id)) _asked(entry, hold),
            ]..sort((a, b) => a.at.compareTo(b.at)))
                .map((line) => line.note),
          ],
        ),
  ];
}

({int at, TaskNote note}) _asked(ChannelTask task, Hold hold) =>
    (at: hold.at ?? task.at, note: (by: hold.by, text: hold.text, media: const <Media>[]));

/// The tasks folded to one line: how many are done, and what the rest ask.
typedef PlanSummary = ({int done, int total, TaskState state, String words});

PlanSummary planSummary(List<GoalTask> plan, {required Set<String> waiting}) {
  int count(bool Function(ChannelTask) keep) => plan.where((t) => keep(t.task)).length;
  final done = count((t) => t.state == TaskState.done);
  final needs = count((t) => waiting.contains(t.id));
  final working = count((t) => t.state == TaskState.working);
  final (state, words) = needs > 0
      ? (TaskState.blocked, '$needs ${needs == 1 ? 'needs' : 'need'} you')
      : working > 0
          ? (TaskState.working, '$working working')
          : done == plan.length
              ? (TaskState.done, 'all done')
              : (TaskState.waiting, 'waiting');
  return (done: done, total: plan.length, state: state, words: words);
}

/// A task's state as its row says it. One held with no question for you (its
/// hard line is parked) waits.
TaskState planState(ChannelTask task, {required Set<String> waiting}) => waiting.contains(task.id)
    ? TaskState.blocked
    : task.state == TaskState.blocked
        ? TaskState.waiting
        : task.state;

/// The goal view's word for a state.
String goalStateWord(TaskState state) => state == TaskState.done ? 'finished' : taskWord(state);
