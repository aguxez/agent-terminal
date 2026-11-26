/// Shapes the screens draw that the gateway does not send: projects (workspaces
/// grouped by repo, worktrees nested), per-harness agent numbers, shell counts.
library;

import '../design/motion.dart';
import '../proto/messages.dart';
import 'app_state.dart';
import 'mention_mark.dart';

final class Project {
  const Project({required this.key, required this.head, required this.main, required this.trees});

  /// `repo:<key>` for a git project, `ws:<id>` for a workspace outside a repo.
  final String key;

  /// What the project is called: the main checkout's label, or the repo name.
  final String head;
  final Workspace? main;
  final List<Workspace> trees;
}

/// Workspaces sharing herdr's `worktree.repo_key` are one project; the main
/// checkout heads it and linked worktrees nest under it.
List<Project> projectsOf(AppState state) {
  final groups = <String, Project>{};
  final order = <String>[];
  for (final w in state.workspaces) {
    final repo = w.repo;
    final key = repo == null ? 'ws:${w.id}' : 'repo:$repo';
    final existing = groups[key];
    if (existing == null) {
      order.add(key);
      groups[key] = Project(
        key: key,
        head: w.linkedWorktree ? (repo ?? w.label) : w.label,
        main: w.linkedWorktree ? null : w,
        trees: w.linkedWorktree ? [w] : const [],
      );
      continue;
    }
    groups[key] = Project(
      key: key,
      head: existing.head,
      main: w.linkedWorktree ? existing.main : w,
      trees: w.linkedWorktree ? [...existing.trees, w] : existing.trees,
    );
  }
  return [for (final key in order) groups[key]!];
}

/// herdr names an agent by harness; the app numbers them within a harness
/// (`agent 01`) so the breadcrumb can name one without printing its title twice.
Map<String, String> agentNumbers(AppState state) {
  final counts = <String, int>{};
  final numbers = <String, String>{};
  for (final pane in state.agents) {
    final name = pane.agent!.harness.name;
    final next = (counts[name] ?? 0) + 1;
    counts[name] = next;
    numbers[pane.id] = next.toString().padLeft(2, '0');
  }
  return numbers;
}

int shellCount(Workspace workspace) => workspace.panes.where((p) => p.agent == null).length;

/// Blocked first, then finished, then working, then resting.
int rankOf(AgentStatus status) => switch (status) {
      AgentStatus.blocked => 0,
      AgentStatus.done => 1,
      AgentStatus.working => 2,
      AgentStatus.idle => 3,
    };

/// Waiting on you (decisions AG, AH): needs you, or finished and not yet opened.
bool isReady(Pane pane) =>
    pane.shown == AgentStatus.blocked || pane.shown == AgentStatus.done && !pane.seen;

/// A workspace marked priority (decision AP): its folder is in [priority].
bool isPriority(Set<String> priority, Workspace? workspace) => priority.contains(workspace?.path);

/// The ready agents, one tap at a time (decision AG): agents in [priority]
/// workspaces first whatever their state (decision AP), then needs you, then
/// finished, oldest first by herdr's session-wide `stateChangeSeq`. One left
/// through the next row with its question open ([skipped]: its seq then, in
/// skip order) waits at the back of the whole queue until its state moves.
List<Pane> readyQueue(
  AppState state, {
  String? exclude,
  Map<String, int> skipped = const {},
  Set<String> priority = const {},
}) {
  final order = skipped.keys.toList();
  int back(Pane p) => skipped[p.id] == p.agent?.stateChangeSeq ? order.indexOf(p.id) + 1 : 0;
  int first(Pane p) => isPriority(priority, state.workspaceOf(p.id)) ? 0 : 1;
  int seq(Pane p) => p.agent?.stateChangeSeq ?? 0;
  int rank(Pane p) => p.shown == AgentStatus.blocked ? 0 : 1;
  return [for (final p in state.agents) if (p.id != exclude && isReady(p)) p]
    ..sort((a, b) {
      final byBack = back(a).compareTo(back(b));
      if (byBack != 0) return byBack;
      final byFirst = first(a).compareTo(first(b));
      if (byFirst != 0) return byFirst;
      final byRank = rank(a).compareTo(rank(b));
      return byRank != 0 ? byRank : seq(a).compareTo(seq(b));
    });
}

List<Pane> agentsOf(Workspace workspace) => [...workspace.panes.where((p) => p.agent != null)]
  ..sort((a, b) {
    final byRank = rankOf(a.shown!).compareTo(rankOf(b.shown!));
    return byRank != 0 ? byRank : a.id.compareTo(b.id);
  });

/// Where Next on Home lands (decisions AG, BG).
sealed class NextTarget {
  const NextTarget();
}

/// The agent's terminal: it waits on you there, or finished with something to
/// read.
final class NextTerminal extends NextTarget {
  const NextTerminal();
}

/// The workspace's channel: a member's hold is a task waiting on you there, so
/// Next opens the log where the question sits.
final class NextChannel extends NextTarget {
  const NextChannel(this.workspace);

  final Workspace workspace;
}

/// What Next opens for [pane]: the channel of the workspace that holds its
/// task, or its terminal when the hold has no board to answer it in.
NextTarget nextTarget(AppState state, Pane pane) {
  if (pane.member?.hold == null) return const NextTerminal();
  final workspace = state.workspaceOf(pane.id);
  if (workspace == null || state.channelOf(workspace.id) == null) return const NextTerminal();
  return NextChannel(workspace);
}

/// `screens › tab 1 › claude 01`, the path the sheet and the breadcrumb share.
String panePath(AppState state, Pane pane) {
  final workspace = state.workspaceOf(pane.id);
  final agent = pane.agent;
  final number = agentNumbers(state)[pane.id];
  final name = agent == null ? 'shell' : '${agent.harness.name} $number';
  return '${workspace?.label ?? ''} › tab ${pane.tab} › $name';
}

/// A folder as the app prints it: `/home/aguxez/workspace` is `~/workspace`.
String shortFolder(String path) => path.replaceFirst(RegExp(r'^/home/[^/]+'), '~');

/// `1 subagent`, `2 subagents`.
String subagentCount(int count) => count == 1 ? '1 subagent' : '$count subagents';

/// `1 process`, `2 processes`.
String processCount(int count) => count == 1 ? '1 process' : '$count processes';

/// The name the app gives an agent everywhere: `codex 01`.
String agentName(AppState state, Pane pane) =>
    '${pane.agent?.harness.name ?? 'agent'} ${agentNumbers(state)[pane.id] ?? '01'}';

/// When [paneId] joined the fleet as a worker a lead started, while decision
/// AE's light is still on it (decision BG); null once it has settled, and for
/// anything that was in the fleet from the start.
DateTime? joining(AppState state, String paneId) {
  final at = state.joined[paneId];
  if (at == null || DateTime.now().difference(at) >= aeLight) return null;
  return at;
}

/// The newest light still on [workspace]'s row for a worker a lead started
/// (decision BG), or null: the row lights once per worker that joins it.
DateTime? joiningRow(AppState state, Workspace workspace) {
  DateTime? newest;
  for (final pane in workspace.panes) {
    final at = joining(state, pane.id);
    if (at != null && (newest == null || at.isAfter(newest))) newest = at;
  }
  return newest;
}

/// The channel's members: the workspace's bound agents, shells out, in Home's
/// rank (needs you first), then by pane id.
List<Pane> channelMembers(Workspace workspace) =>
    [for (final pane in workspace.panes) if (pane.member != null && pane.agent != null) pane]
      ..sort(_stripOrder);

/// Home's rank (needs you first), then by pane id: the strip's own order.
int _stripOrder(Pane a, Pane b) {
  final byRank = rankOf(a.shown ?? AgentStatus.idle).compareTo(rankOf(b.shown ?? AgentStatus.idle));
  return byRank != 0 ? byRank : a.id.compareTo(b.id);
}

/// Every agent the `@` list offers in a channel: its members first, then the
/// other agents in the workspace that are not members yet, in the strip's
/// order. The host binds one the first time the person mentions it there; a
/// shell is never offered.
List<Pane> channelMentionRows(Workspace workspace) {
  final members = channelMembers(workspace);
  final memberIds = {for (final pane in members) pane.id};
  final other = [
    for (final pane in workspace.panes)
      if (pane.member == null && pane.agent != null && !memberIds.contains(pane.id)) pane,
  ]..sort(_stripOrder);
  return [...members, ...other];
}

/// What the channel's dot says: needs you while a task is on hold or a member
/// is blocked, else working while anyone works, else resting.
AgentStatus channelState(List<Pane> members) {
  final states = [for (final m in members) m.shown];
  if (states.contains(AgentStatus.blocked)) return AgentStatus.blocked;
  if (states.contains(AgentStatus.working)) return AgentStatus.working;
  return AgentStatus.idle;
}

/// Who wrote something, as the channel names them: `you`, `codex 01`, `ada`.
String authorName(AppState state, Author author) {
  switch (author) {
    case YouAuthor():
      return 'you';
    case AgentAuthor(:final pane, :final profile):
      final held = pane == null ? null : state.paneById(pane);
      return held == null ? profile : agentName(state, held);
    case SomeoneAuthor(:final handle):
      return handle;
  }
}

/// A task's word in its line: the board's own for every state the design
/// names, `waiting` for one held behind the tasks it needs (decision BH).
String taskWord(TaskState task) => switch (task) {
      TaskState.blocked => 'needs you',
      TaskState.working => 'working',
      TaskState.waiting => 'waiting',
      TaskState.ready => 'ready',
      TaskState.done => 'done',
      TaskState.failed => 'failed',
      TaskState.canceled => 'canceled',
    };

/// A task's line's state column: its word, and who holds it (or the tasks it
/// waits on, for a waiting one). A ready task has no holder, because anyone
/// may take it; a canceled one has none either (decision BH).
String taskHolder(AppState state, ChannelTask task) {
  if (task.state == TaskState.waiting) {
    return [for (final need in task.needs) '#$need'].join(' ');
  }
  if (task.state == TaskState.ready || task.state == TaskState.canceled) return '';
  final holder = task.holder;
  return holder == null ? '' : authorName(state, holder);
}

/// A goal's line's state column (decision BO): its word, and its lead while
/// it works or needs you. A waiting goal has no lead yet; a finished one's
/// lead has ended with it.
String goalHolder(AppState state, ChannelGoal goal) {
  if (goal.state != TaskState.working && goal.state != TaskState.blocked) return '';
  final lead = goal.lead;
  return lead == null ? '' : authorName(state, lead);
}

/// `4 tasks`, `1 task`, and nothing for none: the goal line's middle column.
String goalTasks(int tasks) => switch (tasks) {
      0 => '',
      1 => '1 task',
      _ => '$tasks tasks',
    };

/// The quiet host line under a goal (decision BO): what it waits for, or who
/// closed it. Null when it says nothing.
String? goalSaid(ChannelGoal goal) {
  if (goal.closed case final closed?) {
    return switch (closed) {
      GoalClosedByLead(:final name) when goal.state == TaskState.failed => '$name gave up on #${goal.id}',
      GoalClosedByLead(:final name) => '$name closed #${goal.id}',
      GoalClosedByYou() => 'you closed #${goal.id}',
      GoalClosedItself() => '#${goal.id} closed itself',
    };
  }
  if (goal.state == TaskState.waiting) {
    if (goal.waiting case final running?) return '#${goal.id} waits for a free lead; $running goals run';
  }
  return null;
}

/// What a finished goal left, on the result line: the merge that closed it,
/// its closer's own line, or, failed, the board's reason (`reason` in the
/// log, decision BR). A goal whose lead never started reads failed with the
/// host's reason.
String? goalResult(ChannelGoal goal) => switch (goal.closed) {
      GoalClosedItself(:final commit) =>
        '${commit.length > 7 ? commit.substring(0, 7) : commit} · merged into main',
      GoalClosedByYou() => null,
      _ => goal.state == TaskState.done || goal.state == TaskState.failed ? goal.result : null,
    };

/// A goal as its thread's head draws it: your first line as the title, the
/// rest as its detail, its state, and its lead as holder.
/// Goal [id] of [channel] as the log holds it now, on any page.
ChannelGoal? goalIn(AppState state, String channel, String id) {
  for (final entry in state.channelById(channel)?.held ?? const <ChannelEntry>[]) {
    if (entry is ChannelGoal && entry.id == id) return entry;
  }
  return null;
}

/// A title past this many characters is taken to be a whole spec on one line.
const titleMax = 120;

/// [text] as a title and its detail: the first line is the title, the rest
/// the detail. A first line past [titleMax] ends at its first sentence (a
/// `.`, `?` or `!` then a space and a word that is not lowercase, so `e.g.
/// grey` does not end it) and what follows joins the detail. The host's
/// `title_and_detail` (crates/host/src/board/log.rs) does the same for tasks.
(String, String) titleAndDetail(String text) {
  final trimmed = text.trim();
  final cut = trimmed.indexOf('\n');
  final line = cut < 0 ? trimmed : trimmed.substring(0, cut).trimRight();
  final rest = cut < 0 ? '' : trimmed.substring(cut + 1).trim();
  if (line.runes.length <= titleMax) return (line, rest);
  for (var at = 0; at < line.length; at++) {
    if (!'.?!'.contains(line[at]) || at + 1 >= line.length || line[at + 1] != ' ') continue;
    final more = line.substring(at + 2).trimLeft();
    if (more.isEmpty || _isLowercase(more[0])) continue;
    return (line.substring(0, at + 1), rest.isEmpty ? more : '$more\n$rest');
  }
  return (line, rest);
}

bool _isLowercase(String c) => c == c.toLowerCase() && c != c.toUpperCase();

ChannelTask goalHead(AppState state, ChannelGoal goal) {
  final (title, detail) = titleAndDetail(channelText(state, goal.text));
  return ChannelTask(
    id: goal.id,
    by: goal.by,
    at: goal.at,
    title: title,
    detail: detail,
    state: goal.state,
    holder: goalHolder(state, goal).isEmpty ? null : goal.lead,
    hold: goal.hold,
    result: goal.result,
    finishedAt: goal.finishedAt,
  );
}

/// The ids of the threads that belong to goals the log holds: each goal's
/// own and its tasks'. Their replies sit in the goal's thread, not the
/// channel's log. A task whose goal is older than the page belongs to none.
Map<String, String> _goalThreads(List<ChannelEntry> log) {
  final held = {for (final entry in log) if (entry is ChannelGoal) entry.id};
  return {
    for (final goal in held) goal: goal,
    for (final entry in log)
      if (entry case ChannelTask(:final id, goal: final goal?) when held.contains(goal)) id: goal,
  };
}

/// What a channel's own log draws (decision BO): your goals, the tasks and
/// replies that belong to no goal it holds, and the host's lines.
List<ChannelEntry> channelEntries(List<ChannelEntry> log) {
  final goals = _goalThreads(log);
  return [
    for (final entry in log)
      if (switch (entry) {
        ChannelTask(:final goal) => goal == null || !goals.containsKey(goal),
        ChannelMessage(:final thread) => thread == null || !goals.containsKey(thread),
        ChannelGoal() || ChannelHost() => true,
        ChannelUnknown() => false,
      })
        entry,
  ];
}

/// What a goal's thread draws: the replies in it, its tasks inline where
/// they were posted, and the replies in those tasks' threads.
List<ChannelEntry> goalEntries(List<ChannelEntry> log, String goal) {
  final goals = _goalThreads(log);
  return [
    for (final entry in log)
      if (switch (entry) {
        ChannelTask(goal: final of) => of == goal,
        ChannelMessage(:final thread) => thread != null && goals[thread] == goal,
        ChannelGoal() || ChannelHost() || ChannelUnknown() => false,
      })
        entry,
  ];
}

/// The mention token of a member the fleet holds: `@[<pane id>]`.
String mentionToken(String pane) => '@[$pane]';

final _mentionTail = RegExp(r'@(\S*)$');

/// What follows the last `@`, lower-cased, when the box ends in one: `@cl` is
/// `cl`; `@codex 01 ` (a space after it) and a box with no `@` are null.
String? mentionQuery(String text) => _mentionTail.firstMatch(text)?.group(1)?.toLowerCase();

/// How far into [text] the `@` that opened the list sits.
int mentionStart(String text) => text.lastIndexOf('@');

/// The members the `@` list shows for [query], in the strip's own order.
List<Pane> mentionRows(AppState state, List<Pane> members, String query) => [
      for (final pane in members)
        if (query.isEmpty || agentName(state, pane).toLowerCase().contains(query)) pane,
    ];

final _heldToken = RegExp(r'@\[([^\]]+)\]');

/// [text] as the channel says it: every `@[<pane id>]` becomes `@<member name>`.
String channelText(AppState state, String text) => text.replaceAllMapped(
      _heldToken,
      (hit) {
        final paneId = hit.group(1)!;
        final pane = state.paneById(paneId);
        return pane == null ? '@$paneId' : '@${agentName(state, pane)}';
      },
    );

/// [text] as the channel draws it: [channelText], with each member the fleet
/// holds marked so its `@name` can open that agent (decision BW). A pane the
/// fleet no longer holds stays plain text.
String channelMarkup(AppState state, String text) => text.replaceAllMapped(
      _heldToken,
      (hit) {
        final paneId = hit.group(1)!;
        final pane = state.paneById(paneId);
        return pane == null ? '@$paneId' : mentionMark(pane.id, agentName(state, pane));
      },
    );

/// The text a post sends: each member named `@<name>` becomes the fleet's
/// `@[<pane id>]`, and the panes it names come back for `mentions`. Longest
/// names first, so `@hermes 01` never matches as `@hermes`.
({String text, List<String> mentions}) postedText(
  AppState state,
  String typed,
  List<Pane> members,
) {
  var text = typed;
  final mentioned = <String>[];
  final byName = [
    for (final pane in members) (name: agentName(state, pane), pane: pane),
  ]..sort((a, b) => b.name.length.compareTo(a.name.length));
  for (final member in byName) {
    final token = '@${member.name}';
    if (!text.contains(token)) continue;
    final boundary = RegExp('${RegExp.escape(token)}(?![\\w])');
    if (!boundary.hasMatch(text)) continue;
    text = text.replaceAll(boundary, mentionToken(member.pane.id));
    mentioned.add(member.pane.id);
  }
  return (text: text, mentions: mentioned);
}

/// Folders the session already uses, main checkouts first in herdr's order,
/// as `~/…`: the New workspace form offers them as chips.
List<String> recentFolders(AppState state, {int max = 6}) {
  final seen = <String>{};
  for (final w in state.workspaces) {
    final path = w.path;
    if (path == null || w.linkedWorktree) continue;
    seen.add(shortFolder(path));
    if (seen.length == max) break;
  }
  return seen.toList();
}
