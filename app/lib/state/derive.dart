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

/// A goal's question that waits for you, with the goal it is in.
typedef GoalWait = ({GoalSummary goal, GoalQuestion question});

/// What a workspace's row on Home is made of (decisions CH, CI).
final class WorkspaceFacts {
  const WorkspaceFacts({
    required this.carriesGoals,
    required this.working,
    required this.asked,
    required this.oldest,
    required this.waiting,
  });

  /// Whether this row speaks for its channel's goals. Workspaces sharing a
  /// channel carry the same ones, and only the first of them says so.
  final bool carriesGoals;

  /// Open goals under way, none of which waits for you.
  final int working;

  /// How many questions its goals ask.
  final int asked;

  /// The oldest of them; one the host gives no time counts as older.
  final GoalWait? oldest;

  /// Its agents that wait for you on something no goal asks: a question on
  /// their own screen, or a hold on a task of no goal.
  final List<Pane> waiting;

  int get questions => asked + waiting.length;
}

/// The workspace that speaks for each channel's goals: the first Home draws.
Map<String, String> _goalRows(List<Project> projects) {
  final rows = <String, String>{};
  for (final project in projects) {
    for (final workspace in [?project.main, ...project.trees]) {
      if (workspace.channel case final channel?) rows.putIfAbsent(channel.id, () => workspace.id);
    }
  }
  return rows;
}

/// Every workspace's row, keyed by workspace id.
Map<String, WorkspaceFacts> workspaceFacts(List<Project> projects) {
  final rows = _goalRows(projects);
  return {
    for (final project in projects)
      for (final workspace in [?project.main, ...project.trees])
        workspace.id: _factsOf(
          workspace,
          carries: switch (workspace.channel) { null => true, final channel => rows[channel.id] == workspace.id },
        ),
  };
}

WorkspaceFacts _factsOf(Workspace workspace, {required bool carries}) {
  final goals = workspace.channel?.goals ?? const <GoalSummary>[];
  final held = {for (final goal in goals) for (final question in goal.questions) question.task};
  var asked = 0;
  var working = 0;
  GoalWait? oldest;
  for (final goal in carries ? goals : const <GoalSummary>[]) {
    final underWay = switch (goal.state) {
      TaskState.working || TaskState.ready || TaskState.waiting => true,
      TaskState.blocked || TaskState.done || TaskState.failed || TaskState.canceled => false,
    };
    if (underWay && goal.questions.isEmpty) working++;
    for (final question in goal.questions) {
      asked++;
      if (oldest == null || (question.at ?? 0) < (oldest.question.at ?? 0)) {
        oldest = (goal: goal, question: question);
      }
    }
  }
  return WorkspaceFacts(
    carriesGoals: carries,
    working: working,
    asked: asked,
    oldest: oldest,
    waiting: [
      for (final pane in agentsOf(workspace))
        if (pane.status == AgentStatus.blocked || pane.heldTask != null && !held.contains(pane.heldTask)) pane,
    ],
  );
}

/// How many goals wait for you, each counted once however many rows share it.
int goalsNeedingYou(List<Workspace> workspaces) => {
      for (final workspace in workspaces)
        if (workspace.channel case final channel?)
          for (final goal in channel.goals)
            if (goal.questions.isNotEmpty) (channel.id, goal.id),
    }.length;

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

List<Pane> agentsOf(Workspace workspace) => [...workspace.panes.where((p) => p.agent != null)]
  ..sort((a, b) {
    final byRank = rankOf(a.shown!).compareTo(rankOf(b.shown!));
    return byRank != 0 ? byRank : a.id.compareTo(b.id);
  });

/// `screens › tab 1 › claude 01`, the path the sheet and the breadcrumb share.
String panePath(AppState state, Pane pane) =>
    '${state.workspaceOf(pane.id)?.label ?? ''}${paneTail(state, pane)}';

/// What follows the workspace's name in [panePath], the part that tells one of
/// its panes from another.
String paneTail(AppState state, Pane pane) {
  final agent = pane.agent;
  final number = agentNumbers(state)[pane.id];
  final name = agent == null ? 'shell' : '${agent.harness.name} $number';
  return ' › tab ${pane.tab} › $name';
}

final _homePrefix = RegExp(r'^/home/[^/]+');

/// A folder as the app prints it: `/home/aguxez/workspace` is `~/workspace`.
String shortFolder(String path) => path.replaceFirst(_homePrefix, '~');

/// `1 subagent`, `2 subagents`.
String subagentCount(int count) => count == 1 ? '1 subagent' : '$count subagents';

/// `1 process`, `2 processes`.
String processCount(int count) => count == 1 ? '1 process' : '$count processes';

/// The name the app gives an agent everywhere: `codex 01`.
String agentName(AppState state, Pane pane) =>
    '${pane.agent?.harness.name ?? 'agent'} ${agentNumbers(state)[pane.id] ?? '01'}';

/// Who is told of a message you send the agent in [paneId] (decision CN): the
/// lead of the goal it holds a task of, under the name the app gives it. Null
/// for a lead, an agent on no goal, a shell, and while that goal has no lead.
({String goal, String lead, String name})? leadToTell(AppState state, String paneId) {
  final member = state.paneById(paneId)?.member;
  final goal = member?.goal;
  final tells = member?.tells;
  if (goal == null || tells == null) return null;
  final lead = state.paneById(tells);
  return lead == null ? null : (goal: goal, lead: tells, name: agentName(state, lead));
}

/// What the app calls the lead a notice is for, which may be gone by now;
/// null while no lead was ever up for it.
String? noticeLead(AppState state, LeadNotice notice) {
  if (notice.leadName case final name?) return name;
  final pane = notice.lead == null ? null : state.paneById(notice.lead!);
  return pane == null ? null : agentName(state, pane);
}

/// What stands under your message to a worker once the host knows how telling
/// its goal's lead went (decision CN).
typedef LeadHeard = ({String notice, String lead, bool failed});

/// Null while the lead is still being told, and with no lead to name.
LeadHeard? leadHeard(AppState state, LeadNotice? notice) {
  if (notice == null) return null;
  final failed = switch (notice.state) {
    NoticeTelling() => null,
    NoticeTold() => false,
    NoticeFailed() => true,
  };
  final lead = noticeLead(state, notice);
  return failed == null || lead == null ? null : (notice: notice.id, lead: lead, failed: failed);
}

/// Your messages in one pane that a lead is told of (decision CN).
final class DirectNotices {
  const DirectNotices({this.turns = const {}, this.pending = const {}});

  /// By the index in the pane's turns of a message the harness stored or
  /// holds.
  final Map<int, LeadNotice> turns;

  /// By the id of a prompt the turns do not show yet.
  final Map<int, LeadNotice> pending;
}

/// Which of your messages in [paneId] each notice is about. The host names a
/// message by its words and its time, so notices, oldest first, each take the
/// oldest message left that reads like theirs and is no older.
DirectNotices directNotices(AppState state, String paneId) {
  final notices = [
    for (final notice in state.notices.values)
      if (notice.pane == paneId) notice,
  ]..sort((a, b) => a.at.compareTo(b.at));
  if (notices.isEmpty) return const DirectNotices();
  final stored = state.turns[paneId] ?? const <Turn>[];
  final waiting = state.pending[paneId] ?? const <PendingPrompt>[];
  final turns = <int, LeadNotice>{};
  final pending = <int, LeadNotice>{};
  for (final notice in notices) {
    final words = PendingPrompt.squash(notice.text);
    final turn = stored.indexed.where((entry) {
      final (index, turn) = entry;
      if (turn is! YouTurn || turns.containsKey(index)) return false;
      // A message of attachments alone has no words to know it by.
      if (words.isEmpty && turn.media.isEmpty) return false;
      if (turn.queued) return words.isNotEmpty && PendingPrompt.heldAs(notice.text, turn);
      final at = turn.at;
      return at != null && at >= notice.at - _sameClock && PendingPrompt.squash(turn.text).contains(words);
    }).firstOrNull;
    if (turn != null) {
      turns[turn.$1] = notice;
      continue;
    }
    final prompt = waiting
        .where((prompt) =>
            !pending.containsKey(prompt.id) &&
            prompt.delivery != Delivery.failed &&
            notice.at >= prompt.at - PendingPrompt.clockSlack &&
            PendingPrompt.squash(prompt.text) == words)
        .firstOrNull;
    if (prompt != null) pending[prompt.id] = notice;
  }
  return DirectNotices(turns: turns, pending: pending);
}

/// How far before a notice's time its message may be stored: both are the
/// host's clock, read in whole seconds.
const _sameClock = 5;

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

/// The one line under a stalled goal.
String stalledLine(String lead) => '${lead.isEmpty ? 'its lead' : lead} stopped without finishing';

/// A goal's line's state column (decision BO): its word, and its lead while
/// it works or needs you. A waiting goal has no lead yet; a finished one's
/// lead has ended with it.
String goalHolder(AppState state, ChannelGoal goal) {
  if (goal.state != TaskState.working && goal.state != TaskState.blocked) return '';
  final lead = goal.lead;
  return lead == null ? '' : authorName(state, lead);
}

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
/// own and its tasks'. A task whose goal is older than the page belongs to none.
Map<String, String> _goalThreads(List<ChannelEntry> log) {
  final held = {for (final entry in log) if (entry is ChannelGoal) entry.id};
  return {
    for (final goal in held) goal: goal,
    for (final entry in log)
      if (entry case ChannelTask(:final id, goal: final goal?) when held.contains(goal)) id: goal,
  };
}

/// What a goal's thread draws: the replies in it, its tasks inline where
/// they were posted, and the replies in those tasks' threads. With [writes],
/// also the host's line for each message you wrote to one of its workers
/// directly (decision CN).
List<ChannelEntry> goalEntries(List<ChannelEntry> log, String goal, {bool writes = false}) {
  final goals = _goalThreads(log);
  return [
    for (final entry in log)
      if (switch (entry) {
        ChannelTask(goal: final of) => of == goal,
        ChannelMessage(:final thread) => thread != null && goals[thread] == goal,
        ChannelHost(did: HostWrote(goal: final of)) => writes && of == goal,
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
