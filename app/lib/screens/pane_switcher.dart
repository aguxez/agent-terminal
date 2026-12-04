/// The pane switcher: every pane in the session, grouped by project with
/// linked worktrees nested under their project, in one bottom sheet. Its
/// heading can hide the resting agents and the shells (decision AZ).
library;

import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../design/focus_ring.dart';
import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import 'home.dart' show HoldName;
import 'menu_parts.dart' show BlurIn;

class PaneSwitcher extends StatefulWidget {
  const PaneSwitcher({
    required this.state,
    required this.currentPaneId,
    required this.onPick,
    required this.onClose,
    this.onWorkspaceMenu,
    this.onAgentPeek,
    this.activeOnly = false,
    this.onActiveOnly,
    this.docked = false,
    super.key,
  });

  final AppState state;
  final String? currentPaneId;
  final ValueChanged<Pane> onPick;
  final VoidCallback onClose;

  /// Drawn in a supporting pane rather than in a bottom sheet (decision BD):
  /// the pane owns the paper, the left edge and the height, and a pane is not
  /// something you pull or dismiss with a button, so the grab bar and Close go.
  final bool docked;

  /// Holds a workspace's heading: the same workspace menu as on Home.
  final ValueChanged<Workspace>? onWorkspaceMenu;

  /// Holds an agent's row: its peek.
  final ValueChanged<Pane>? onAgentPeek;

  /// `active` is picked: only agents working, needing you or finished are
  /// listed, while any is.
  final bool activeOnly;

  /// Picks `all` or `active`; without it the heading has no filter.
  final ValueChanged<bool>? onActiveOnly;

  @override
  State<PaneSwitcher> createState() => _PaneSwitcherState();
}

class _PaneSwitcherState extends State<PaneSwitcher> {
  /// What was tapped, until the setting comes back with it.
  bool? _picked;

  /// The sheet's height when the filter last changed: it keeps it, so the
  /// choice stays under the thumb while the list refills.
  double? _held;

  @override
  void didUpdateWidget(PaneSwitcher old) {
    super.didUpdateWidget(old);
    if (old.activeOnly != widget.activeOnly) _picked = null;
  }

  void _pick(bool on) {
    final height = context.size?.height;
    setState(() {
      _picked = on;
      _held = height;
    });
    widget.onActiveOnly?.call(on);
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final onWorkspaceMenu = widget.onWorkspaceMenu;
    final onAgentPeek = widget.onAgentPeek;
    final active = state.workspaces
        .expand((w) => w.panes)
        .where(_active)
        .length;
    // With nobody active the pick stays saved and the list shows everything.
    final only = (_picked ?? widget.activeOnly) && active > 0;
    bool keep(Pane pane) => !only || _active(pane);
    bool any(Workspace? w) => w != null && w.panes.any(keep);
    final projects = [
      for (final p in projectsOf(state))
        if (any(p.main) || p.trees.any(any)) p,
    ];
    final numbers = agentNumbers(state);
    // herdr numbers workspaces in the order the host sends them.
    String number(Workspace w) =>
        (state.workspaces.indexOf(w) + 1).toString().padLeft(2, '0');
    final docked = widget.docked;
    final maxHeight = MediaQuery.sizeOf(context).height * 0.85;
    final filter = widget.onActiveOnly;
    final list = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final project in projects)
          _ProjectGroup(
            project: project,
            number: number,
            keep: any,
            onMenu: onWorkspaceMenu,
            rows: (workspace, where) => [
              for (final pane in workspace.panes.where(keep))
                _PaneRow(
                  pane: pane,
                  number: numbers[pane.id] ?? '01',
                  where: where,
                  current: pane.id == widget.currentPaneId,
                  onTap: () => widget.onPick(pane),
                  onHold: onAgentPeek == null ? null : () => onAgentPeek(pane),
                ),
            ],
          ),
      ],
    );

    // SheetSurface pads its child, which a scrolling list can't flex inside.
    return Container(
      // A docked pane fills the height it was given; a sheet only takes what
      // its list needs, up to 85% of the screen.
      constraints: docked
          ? const BoxConstraints.expand()
          : BoxConstraints(maxHeight: maxHeight, minHeight: math.min(_held ?? 0, maxHeight)),
      decoration: docked
          ? null
          : BoxDecoration(
              color: AtColors.paper,
              border: Border(top: BorderSide(color: AtColors.line)),
            ),
      child: Column(
        mainAxisSize: docked ? MainAxisSize.max : MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!docked) ...[
            const SizedBox(height: 10),
            Center(child: Container(width: 32, height: 3, color: AtColors.line)),
          ],
          Padding(
            padding: EdgeInsets.fromLTRB(
              AtSpace.edgeSheet,
              docked ? 10 : 4,
              12,
              8,
            ),
            // One line where it fits; large text puts the controls under the title.
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Semantics(
                  header: true,
                  child: Text(
                    'Switch pane',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AtText.title.copyWith(fontSize: 20),
                  ),
                ),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (filter != null)
                      AtSegmented<bool>(
                        options: [
                          (value: false, text: 'all', label: 'All panes', enabled: true),
                          (
                            value: true,
                            text: 'active · $active',
                            label: 'Active, $active agent${active == 1 ? '' : 's'}',
                            enabled: active > 0,
                          ),
                        ],
                        value: only,
                        onChanged: (on) {
                          if (on != only) _pick(on);
                        },
                      ),
                    if (!docked)
                      // A supporting pane is not modal, so it has nothing to close:
                      // Back and the header glyph do that (decision BD).
                      AtButton(
                        label: 'Close',
                        look: ButtonLook.ghost,
                        small: true,
                        expand: false,
                        onPressed: widget.onClose,
                      ),
                  ],
                ),
              ],
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
              padding: EdgeInsets.only(bottom: 16 + MediaQuery.paddingOf(context).bottom),
              // Only a change of filter refills with the blur, never the sheet opening.
              child: _held == null ? list : BlurIn(key: ValueKey(only), child: list),
            ),
          ),
        ],
      ),
    );
  }

  /// Working, needing you or finished: everything but resting agents and shells.
  static bool _active(Pane pane) => switch (pane.shown) {
        AgentStatus.working || AgentStatus.blocked || AgentStatus.done => true,
        _ => false,
      };
}

class _ProjectGroup extends StatelessWidget {
  const _ProjectGroup({
    required this.project,
    required this.number,
    required this.rows,
    required this.keep,
    this.onMenu,
  });

  final Project project;

  /// Whether a workspace has a row under the filter.
  final bool Function(Workspace?) keep;
  final String Function(Workspace) number;
  final List<Widget> Function(Workspace workspace, String where) rows;
  final ValueChanged<Workspace>? onMenu;

  Widget _heading(Workspace? workspace, Widget child) {
    final open = onMenu;
    if (workspace == null || open == null) return child;
    return FocusRing(
      onActivate: () => open(workspace),
      onKey: {LogicalKeyboardKey.contextMenu: () => open(workspace)},
      child: HoldName(
        label: '${workspace.label}, workspace menu',
        onOpen: () => open(workspace),
        child: child,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final main = project.main;
    return Container(
      padding: const EdgeInsets.only(top: 10, bottom: 6),
      decoration: BoxDecoration(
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
                    child: Text(project.head, style: AtText.ui),
                  ),
                  if (main != null) Lbl(number(main)),
                ],
              ),
            ),
          ),
          if (main != null) ...rows(main, '${project.head}, main checkout'),
          for (final tree in project.trees.where(keep))
            // A worktree lives inside its project: indented under a hairline,
            // never a peer of it.
            Container(
              margin: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 4, 0, 2),
              decoration: BoxDecoration(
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
                            child: Text(
                              tree.label,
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

  /// Opens the agent peek; shells have none.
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
      return FocusRing(
        inside: true,
        onActivate: onTap,
        onKey: {LogicalKeyboardKey.contextMenu: hold},
        child: HoldName(label: label, selected: current, onTap: onTap, onOpen: hold, child: row),
      );
    }
    return Semantics(
      button: true,
      selected: current,
      label: label,
      onTap: onTap,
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
              ? Border(left: BorderSide(color: AtColors.ink, width: 2))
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
