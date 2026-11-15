/// The pane switcher: every pane in the session, grouped by project with
/// linked worktrees nested under their project, in one bottom sheet.
library;

import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import 'home.dart' show HoldName;

class PaneSwitcher extends StatelessWidget {
  const PaneSwitcher({
    required this.state,
    required this.currentPaneId,
    required this.onPick,
    required this.onClose,
    this.onWorkspaceMenu,
    this.onAgentMenu,
    this.priority = const {},
    super.key,
  });

  final AppState state;
  final String currentPaneId;
  final ValueChanged<Pane> onPick;
  final VoidCallback onClose;

  /// Holds a workspace's heading: the same workspace menu as on Home.
  final ValueChanged<Workspace>? onWorkspaceMenu;

  /// Holds an agent's row: the same agent menu as on Home.
  final ValueChanged<Pane>? onAgentMenu;

  /// Folders marked priority (decision AP): their headings carry the mark.
  final Set<String> priority;

  @override
  Widget build(BuildContext context) {
    final numbers = agentNumbers(state);
    // herdr numbers workspaces in the order the host sends them.
    String number(Workspace w) =>
        (state.workspaces.indexOf(w) + 1).toString().padLeft(2, '0');
    final maxHeight = MediaQuery.sizeOf(context).height * 0.85;

    // SheetSurface pads its child, which a scrolling list can't flex inside.
    return Container(
      constraints: BoxConstraints(maxHeight: maxHeight),
      decoration: const BoxDecoration(
        color: AtColors.paper,
        border: Border(top: BorderSide(color: AtColors.line)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 10),
          Center(child: Container(width: 32, height: 3, color: AtColors.line)),
          Padding(
            padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 4, 12, 8),
            child: Row(
              children: [
                Expanded(
                  child: Semantics(
                    header: true,
                    child: Text('Switch pane', style: AtText.title.copyWith(fontSize: 20)),
                  ),
                ),
                AtButton(
                  label: 'Close',
                  look: ButtonLook.ghost,
                  small: true,
                  expand: false,
                  onPressed: onClose,
                ),
              ],
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
              padding: EdgeInsets.only(bottom: 16 + MediaQuery.paddingOf(context).bottom),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final project in projectsOf(state))
                    _ProjectGroup(
                      project: project,
                      number: number,
                      marked: (w) => isPriority(priority, w),
                      onMenu: onWorkspaceMenu,
                      rows: (workspace, where) => [
                        for (final pane in workspace.panes)
                          _PaneRow(
                            pane: pane,
                            number: numbers[pane.id] ?? '01',
                            where: where,
                            current: pane.id == currentPaneId,
                            onTap: () => onPick(pane),
                            onHold: onAgentMenu == null ? null : () => onAgentMenu!(pane),
                          ),
                      ],
                    ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ProjectGroup extends StatelessWidget {
  const _ProjectGroup({
    required this.project,
    required this.number,
    required this.rows,
    required this.marked,
    this.onMenu,
  });

  final Project project;
  final String Function(Workspace) number;
  final bool Function(Workspace?) marked;
  final List<Widget> Function(Workspace workspace, String where) rows;
  final ValueChanged<Workspace>? onMenu;

  Widget _heading(Workspace? workspace, Widget child) {
    final open = onMenu;
    if (workspace == null || open == null) return child;
    return HoldName(
      label: '${workspace.label}${marked(workspace) ? ', priority' : ''}, workspace menu',
      onOpen: () => open(workspace),
      child: child,
    );
  }

  @override
  Widget build(BuildContext context) {
    final main = project.main;
    return Container(
      padding: const EdgeInsets.only(top: 10, bottom: 6),
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: AtColors.line)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _heading(
            main,
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AtSpace.edgeSheet,
                0,
                AtSpace.edgeSheet,
                4,
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Expanded(
                    child: Text.rich(
                      TextSpan(children: [TextSpan(text: project.head), if (marked(main)) priorityMarkSpan]),
                      style: AtText.ui,
                    ),
                  ),
                  if (main != null) Lbl(number(main)),
                ],
              ),
            ),
          ),
          if (main != null) ...rows(main, '${project.head}, main checkout'),
          for (final tree in project.trees)
            // A worktree lives inside its project: indented under a hairline,
            // never a peer of it.
            Container(
              margin: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 4, 0, 2),
              decoration: const BoxDecoration(
                border: Border(left: BorderSide(color: AtColors.line)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _heading(
                    tree,
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        12,
                        8,
                        AtSpace.edgeSheet,
                        2,
                      ),
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.baseline,
                        textBaseline: TextBaseline.alphabetic,
                        children: [
                          Expanded(
                            child: Text.rich(
                              TextSpan(children: [TextSpan(text: tree.label), if (marked(tree)) priorityMarkSpan]),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AtText.ui,
                            ),
                          ),
                          const SizedBox(width: 8),
                          Lbl('worktree · ${number(tree)}'),
                        ],
                      ),
                    ),
                  ),
                  ...rows(tree, '${tree.label} worktree of ${project.head}'),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _PaneRow extends StatelessWidget {
  const _PaneRow({
    required this.pane,
    required this.number,
    required this.where,
    required this.current,
    required this.onTap,
    this.onHold,
  });

  final Pane pane;
  final String number;
  final String where;
  final bool current;
  final VoidCallback onTap;

  /// Opens the agent menu; shells have none.
  final VoidCallback? onHold;

  @override
  Widget build(BuildContext context) {
    final agent = pane.agent;
    final name = agent == null ? 'shell' : '${agent.harness.name} $number';
    final word = pane.shown?.word ?? 'shell';
    final sub = pane.title.trim();
    final label = '$name, $where, tab ${pane.tab}, $word${current ? ', current' : ''}';
    final hold = onHold;
    final row = _row(agent, name, sub);
    if (agent != null && hold != null) {
      return HoldName(label: label, selected: current, onTap: onTap, onOpen: hold, child: row);
    }
    return Semantics(
      button: true,
      selected: current,
      label: label,
      excludeSemantics: true,
      child: Pressable(onTap: onTap, child: row),
    );
  }

  Widget _row(AgentKind? agent, String name, String sub) => Container(
        constraints: const BoxConstraints(minHeight: AtSizes.paneRowH),
        // The ink edge takes its width out of the padding so nothing shifts.
        padding: EdgeInsets.fromLTRB(
          AtSpace.edgeSheet - (current ? 2 : 0),
          6,
          AtSpace.edgeSheet,
          6,
        ),
        decoration: BoxDecoration(
          color: current ? AtColors.tile : null,
          border: current
              ? const Border(left: BorderSide(color: AtColors.ink, width: 2))
              : null,
        ),
        child: Row(
          children: [
            SizedBox(
              width: 24,
              child: Center(
                child: agent == null
                    ? const Glyph(GlyphShape.shell, size: 22)
                    : AgentLogo(agent.harness.name, size: 22),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(name, style: AtText.ui),
                  const SizedBox(height: 2),
                  Text(
                    sub.isEmpty ? 'tab ${pane.tab}' : 'tab ${pane.tab} · $sub',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AtText.label.copyWith(color: AtColors.mu),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 12),
            StatusDot(
              blocked: pane.shown == AgentStatus.blocked,
              color: switch (pane.shown) {
                AgentStatus.working => AtColors.stWorking,
                AgentStatus.done => AtColors.stDone,
                _ => AtColors.stIdle,
              },
            ),
          ],
        ),
      );
}
