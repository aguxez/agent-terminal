/// What the agent strip, a no-lead row and the peek draw for one of a
/// workspace's agents (decisions CH, CJ), read from the fleet.
library;

import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import '../state/workspace_goals.dart';
import 'agent_peek.dart';
import 'question_block.dart';
import 'strip_tile.dart';

/// Without the host no agent's state is known now.
bool agentsStale(AppState state) =>
    state.connection == Connection.offline || state.connection == Connection.reconnecting;

TileAgent tileAgent(AppState state, Pane pane, {String? leads}) => TileAgent(
      id: pane.id,
      name: agentName(state, pane),
      harness: pane.agent?.harness.name ?? 'shell',
      status: agentsStale(state) ? null : pane.shown,
      leads: leads,
    );

/// The task the question on [pane]'s screen is about, for its header.
AskTask? askTaskOf(AppState state, Pane pane) {
  final workspace = state.workspaceOf(pane.id);
  final task = workspace == null ? null : paneTask(state, workspace, pane);
  return task == null ? null : (id: task.id, title: channelText(state, task.title));
}

PeekAgent peekAgent(AppState state, Workspace workspace, WorkspaceModel model, Pane pane) {
  final stale = agentsStale(state);
  final goals = model.goals.toList();
  final leads = model.leads[pane.id];
  final held = pane.member?.hold ?? pane.member?.workerOf;
  final task = paneTask(state, workspace, pane);
  final goalId = leads ??
      pane.member?.goal ??
      task?.goal ??
      goals.where((goal) => goal.questions.any((q) => q.task == held)).firstOrNull?.id;
  final goal = goalId == null ? null : goals.where((goal) => goal.id == goalId).firstOrNull;
  final question = state.questionFor(pane.id);
  final asks = !stale && pane.shown == AgentStatus.blocked && question != null;
  final loose = stale || asks ? null : looseHold(state, workspace, pane);
  final waits = goals
      .expand((goal) => goal.questions)
      .where((q) => q.task == pane.member?.hold)
      .firstOrNull;
  return PeekAgent(
    tile: tileAgent(state, pane, leads: leads),
    workspace: workspace.label,
    tab: pane.tab,
    goal: goal == null
        ? null
        : PeekGoal(
            id: goal.id,
            title: goal.row.title,
            task: task == null || task.id == goal.id
                ? null
                : (id: task.id, title: channelText(state, task.title)),
          ),
    question: asks
        ? PeekQuestion(PaneAsk(question), task: askTaskOf(state, pane))
        : loose == null
            ? null
            : PeekQuestion(
                LooseHoldAsk(channelText(state, loose.hold.text)),
                task: (id: loose.task.id, title: channelText(state, loose.task.title)),
              ),
    doing: waits == null ? pane.displayTitle : channelText(state, waits.text),
    lastSeen: stale ? pane.shown : null,
  );
}
