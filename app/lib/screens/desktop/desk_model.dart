/// The desk's data (decision CQ): what its pane holds, which goals its rail
/// lists, what waits for you and what search finds. No widgets and no I/O.
library;

import 'package:flutter/widgets.dart' show StringCharacters;

import '../../proto/messages.dart';
import '../../state/app_state.dart';
import '../../state/derive.dart';
import '../../state/workspace_goals.dart';

/// What the desk's right pane holds.
sealed class DeskPane {
  const DeskPane();
}

final class DeskGoalPane extends DeskPane {
  const DeskGoalPane({required this.workspaceId, required this.goalId, this.askedTask});

  final String workspaceId;
  final String goalId;

  /// The task whose question the pane was opened to answer.
  final String? askedTask;
}

final class DeskTerminalPane extends DeskPane {
  const DeskTerminalPane({required this.paneId, this.since = false, this.startedIn});

  final String paneId;

  /// Opened on what happened since it was last seen.
  final bool since;

  /// The folder of the agent this pane was just started for.
  final String? startedIn;
}

final class DeskSettingsPane extends DeskPane {
  const DeskSettingsPane();
}

final class DeskConnectPane extends DeskPane {
  const DeskConnectPane({required this.lost});

  /// The pairing was lost, rather than a new one asked for.
  final bool lost;
}

/// The first two letters a person sees, so an emoji-first name keeps its emoji.
String deskMark2(String name) {
  final mark = name.trim().characters.take(2).toString();
  return mark.isEmpty ? '·' : mark;
}

/// A count that must fit a square.
String deskCapCount(int count, int max) => count > max ? '$max+' : '$count';

/// Paths and hosts differ at their end, so both ends are kept.
String deskMidTruncate(String text, {int max = 40}) {
  final letters = text.characters;
  if (letters.length <= max) return text;
  final head = (max * 0.4).ceil();
  final tail = (max * 0.6).floor() - 1;
  return '${letters.take(head)}…${letters.takeLast(tail)}';
}

/// The goals listed under a workspace's row: what needs you, then what works,
/// then the rest, in the order given. The open one always stays listed.
List<WorkspaceGoal> deskShownGoals(List<WorkspaceGoal> goals, {String? openGoalId, int limit = 12}) {
  int rank(WorkspaceGoal goal) => goal.questions.isNotEmpty
      ? 0
      : goal.row.state == GoalRowState.working
          ? 1
          : 2;
  final shown = [
    for (var r = 0; r <= 2; r++) ...goals.where((goal) => rank(goal) == r),
  ].take(limit).toList();
  final open = goals.where((goal) => goal.id == openGoalId).firstOrNull;
  if (open != null && shown.isNotEmpty && !shown.contains(open)) shown.last = open;
  return shown;
}

typedef DeskAsk = ({Workspace workspace, WorkspaceGoal goal, String task, String by, String text, int? at});

/// Every goal once, though several workspaces may share a channel.
Iterable<({Workspace workspace, WorkspaceModel model, WorkspaceGoal goal})> _goals(
  AppState state,
  Map<String, WorkspaceModel> models,
) sync* {
  final seen = <(String?, String)>{};
  for (final workspace in state.workspaces) {
    final model = models[workspace.id] ??= workspaceModel(state, workspace.id);
    for (final goal in model.goals) {
      if (seen.add((workspace.channel?.id, goal.id))) yield (workspace: workspace, model: model, goal: goal);
    }
  }
}

/// Every question waiting for you, oldest first; one with no time goes last.
List<DeskAsk> deskAllAsks(AppState state) {
  final asks = <DeskAsk>[
    for (final (:workspace, model: _, :goal) in _goals(state, {}))
      for (final question in goal.questions)
        (
          workspace: workspace,
          goal: goal,
          task: question.task,
          by: _named(state, question.by),
          text: titleAndDetail(channelText(state, question.text)).$1,
          at: question.at,
        ),
  ];
  // Indexed, because List.sort does not keep the order of equal times.
  final order = List.generate(asks.length, (i) => i)
    ..sort((a, b) {
      final x = asks[a].at;
      final y = asks[b].at;
      final byTime = x == null
          ? (y == null ? 0 : 1)
          : y == null
              ? -1
              : x.compareTo(y);
      return byTime != 0 ? byTime : a.compareTo(b);
    });
  return [for (final i in order) asks[i]];
}

String _named(AppState state, Author author) {
  final name = authorName(state, author);
  return name.isEmpty ? 'an agent' : name;
}

/// Search lists its groups in this order.
enum DeskSearchGroup { workspaces, goals, agents, actions }

enum DeskSearchStatus {
  needsYou('needs you'),
  working('working'),
  resting('resting'),
  finished('finished'),
  failed('failed'),
  canceled('canceled');

  const DeskSearchStatus(this.word);

  final String word;
}

final class DeskSearchEntry {
  const DeskSearchEntry({
    required this.group,
    required this.title,
    required this.actionId,
    this.subtitle = '',
    this.status,
    this.harnessKind,
    this.isTerminalIcon = false,
    this.shortcutKeys,
  });

  final DeskSearchGroup group;
  final String title;
  final String subtitle;
  final DeskSearchStatus? status;
  final Harness? harnessKind;
  final bool isTerminalIcon;
  final String? shortcutKeys;

  /// What choosing it does: `workspace:<id>`, `goal:<workspace>:<goal>`,
  /// `terminal:<pane>`, or one of `next`, `terminal`, `new-workspace`, `rail`,
  /// `settings` and `keys`.
  final String actionId;
}

DeskSearchStatus _goalStatus(GoalRowState state) => switch (state) {
      GoalRowState.needsYou => DeskSearchStatus.needsYou,
      GoalRowState.working => DeskSearchStatus.working,
      GoalRowState.finished => DeskSearchStatus.finished,
      GoalRowState.failed => DeskSearchStatus.failed,
      GoalRowState.canceled => DeskSearchStatus.canceled,
    };

DeskSearchStatus _agentStatus(AgentStatus status) => switch (status) {
      AgentStatus.blocked => DeskSearchStatus.needsYou,
      AgentStatus.working => DeskSearchStatus.working,
      AgentStatus.done => DeskSearchStatus.finished,
      AgentStatus.idle => DeskSearchStatus.resting,
    };

/// Everything search can find: workspaces, goals, agents, then actions.
List<DeskSearchEntry> deskBuildSearchEntries(AppState state, {required bool railCollapsed, required int askCount}) {
  final models = <String, WorkspaceModel>{
    for (final workspace in state.workspaces) workspace.id: workspaceModel(state, workspace.id),
  };
  final goals = _goals(state, models).toList(growable: false);
  return [
    for (final workspace in state.workspaces)
      DeskSearchEntry(
        group: DeskSearchGroup.workspaces,
        title: workspace.label,
        subtitle: deskMidTruncate(shortFolder(workspace.path ?? ''), max: 56),
        status: models[workspace.id]!.goals.any((g) => g.questions.isNotEmpty)
            ? DeskSearchStatus.needsYou
            : models[workspace.id]!.goals.any((g) => g.row.state == GoalRowState.working)
                ? DeskSearchStatus.working
                : DeskSearchStatus.resting,
        actionId: 'workspace:${workspace.id}',
      ),
    for (final (:workspace, model: _, :goal) in goals)
      DeskSearchEntry(
        group: DeskSearchGroup.goals,
        title: '#${goal.id} ${goal.row.title}',
        subtitle: [
          workspace.label,
          goal.row.state.word,
          if (goal.row.lead case final lead?) 'lead $lead',
        ].join(' · '),
        status: _goalStatus(goal.row.state),
        actionId: 'goal:${workspace.id}:${goal.id}',
      ),
    for (final workspace in state.workspaces)
      for (final pane in agentsOf(workspace)) _agentEntry(state, workspace, models[workspace.id]!, pane),
    if (askCount > 0)
      DeskSearchEntry(
        group: DeskSearchGroup.actions,
        title: 'Next that needs you',
        subtitle: '$askCount waiting',
        shortcutKeys: 'N',
        actionId: 'next',
      ),
    DeskSearchEntry(
      group: DeskSearchGroup.actions,
      title: 'Open terminal',
      subtitle: '${state.host} · herdr',
      isTerminalIcon: true,
      shortcutKeys: 'T',
      actionId: 'terminal',
    ),
    const DeskSearchEntry(group: DeskSearchGroup.actions, title: 'New workspace', actionId: 'new-workspace'),
    DeskSearchEntry(
      group: DeskSearchGroup.actions,
      title: railCollapsed ? 'Expand the rail' : 'Collapse the rail',
      shortcutKeys: '[',
      actionId: 'rail',
    ),
    const DeskSearchEntry(group: DeskSearchGroup.actions, title: 'Settings', actionId: 'settings'),
    const DeskSearchEntry(group: DeskSearchGroup.actions, title: 'Keyboard shortcuts', shortcutKeys: '?', actionId: 'keys'),
  ];
}

/// An agent opens its goal, or its terminal when it is on none.
DeskSearchEntry _agentEntry(AppState state, Workspace workspace, WorkspaceModel model, Pane pane) {
  final member = pane.member;
  final goal = member?.goal ?? model.leads[pane.id];
  final status = pane.shown!;
  final doing = goal == null
      ? _agentStatus(status).word
      : '${(member?.lead ?? false) || model.leads.containsKey(pane.id) ? 'leads' : 'works on'} #$goal';
  return DeskSearchEntry(
    group: DeskSearchGroup.agents,
    title: agentName(state, pane),
    subtitle: '${workspace.label} › tab ${pane.tab} · $doing',
    status: _agentStatus(status),
    harnessKind: pane.agent!.harness,
    actionId: goal == null ? 'terminal:${pane.id}' : 'goal:${workspace.id}:$goal',
  );
}

final _whitespace = RegExp(r'\s+');

/// The entries holding every word of [query] in their title, subtitle or group,
/// the first few of each group, and how many more each group left out.
({List<DeskSearchEntry> shown, Map<DeskSearchGroup, int> more}) deskFilterSearch(
  List<DeskSearchEntry> entries,
  String query,
) {
  final words = query.toLowerCase().split(_whitespace).where((word) => word.isNotEmpty).toList(growable: false);
  final per = words.isEmpty ? 6 : 20;
  final seen = <DeskSearchGroup, int>{};
  final shown = <DeskSearchEntry>[];
  for (final entry in entries) {
    final text = '${entry.title} ${entry.subtitle} ${entry.group.name}'.toLowerCase();
    if (!words.every(text.contains)) continue;
    final count = seen[entry.group] = (seen[entry.group] ?? 0) + 1;
    if (count <= per) shown.add(entry);
  }
  return (
    shown: shown,
    more: {
      for (final MapEntry(:key, :value) in seen.entries)
        if (value > per) key: value - per,
    },
  );
}
