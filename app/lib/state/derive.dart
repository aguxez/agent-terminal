/// Shapes the screens draw that the gateway does not send: projects (workspaces
/// grouped by repo, worktrees nested), per-harness agent numbers, shell counts.
library;

import '../proto/messages.dart';
import 'app_state.dart';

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

List<Pane> agentsOf(Workspace workspace) => [...workspace.panes.where((p) => p.agent != null)]
  ..sort((a, b) {
    final byRank = rankOf(a.agent!.status).compareTo(rankOf(b.agent!.status));
    return byRank != 0 ? byRank : a.id.compareTo(b.id);
  });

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
