/// The workspace drawer: every agent in a workspace as a named row, so
/// several of one kind stay apart. Opened by tapping a workspace row on Home.
library;

import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import 'home.dart';
import 'menu_parts.dart';

/// Any row opens that pane's terminal; a waiting agent's question is answered there.
class WorkspaceDrawer extends StatelessWidget {
  const WorkspaceDrawer({
    required this.state,
    required this.workspace,
    required this.onOpenTerminal,
    this.onAgentMenu,
    this.priority = false,
    super.key,
  });

  final AppState state;
  final Workspace workspace;
  final ValueChanged<Pane> onOpenTerminal;

  /// Holding an agent's row: its options, as holding its tile on Home.
  final ValueChanged<Pane>? onAgentMenu;

  /// Marked priority (decision AP): the mark leads the folder line.
  final bool priority;

  bool get _stale => state.connection == Connection.offline || state.connection == Connection.reconnecting;

  @override
  Widget build(BuildContext context) => SheetSurface(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 6, AtSpace.edgeSheet, AtSpace.space5),
        child: _list(context),
      );

  Widget _list(BuildContext context) {
    final agents = agentsOf(workspace);
    final shells = [...workspace.panes.where((p) => p.agent == null)];
    final numbers = agentNumbers(state);
    final path = workspace.path;
    final folder = path == null ? '' : shortFolder(path);
    final tally = [
      if (agents.isNotEmpty) '${agents.length} agent${agents.length == 1 ? '' : 's'}',
      if (shells.isNotEmpty) '${shells.length} shell${shells.length == 1 ? '' : 's'}',
    ].join(' · ');
    final name = priority ? '${workspace.label}, priority' : workspace.label;
    return Semantics(
      label: tally.isEmpty ? name : '$name, $tally',
      explicitChildNodes: true,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.7),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  if (priority) const PriorityMark(leading: true),
                  Expanded(child: Lbl(folder)),
                  const SizedBox(width: AtSpace.space3),
                  Lbl(tally),
                ],
              ),
              MenuRows(
                children: [
                  for (final pane in agents)
                    _AgentRow(
                      pane: pane,
                      number: numbers[pane.id] ?? '01',
                      stale: _stale,
                      join: joining(state, pane.id),
                      onTap: () => onOpenTerminal(pane),
                      onHold: onAgentMenu == null ? null : () => onAgentMenu!(pane),
                    ),
                  for (final pane in shells)
                    _ShellRow(pane: pane, folder: folder, onTap: () => onOpenTerminal(pane)),
                ],
              ),
              if (state.connection == Connection.offline)
                MenuNote('// ${state.host} is offline, so this is the last snapshot'),
              if (state.connection == Connection.reconnecting)
                MenuNote('// reconnecting to ${state.host}', ring: true),
            ],
          ),
        ),
      ),
    );
  }
}

/// One hairline row: a 40px tile, the name over one line of detail, and
/// whatever the right side says.
class _Row extends StatelessWidget {
  const _Row({
    required this.label,
    required this.tile,
    required this.name,
    required this.tab,
    required this.detail,
    required this.quiet,
    required this.onTap,
    this.onHold,
    this.trailing = const [],
  });

  final String label;
  final Widget tile;
  final String name;
  final int tab;
  final String detail;
  final bool quiet;
  final VoidCallback onTap;
  final VoidCallback? onHold;
  final List<Widget> trailing;

  @override
  Widget build(BuildContext context) {
    final row = Container(
      constraints: const BoxConstraints(minHeight: AtSizes.rowMin),
      padding: const EdgeInsets.symmetric(vertical: 10),
      decoration: const BoxDecoration(
        border: Border(bottom: BorderSide(color: AtColors.line)),
      ),
      child: Row(
        children: [
          tile,
          const SizedBox(width: AtSpace.space3),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.baseline,
                  textBaseline: TextBaseline.alphabetic,
                  children: [
                    Flexible(
                      child: Text(
                        name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AtText.ui.copyWith(fontSize: AtType.textBody, height: 1.25),
                      ),
                    ),
                    const SizedBox(width: AtSpace.space2),
                    Lbl('tab $tab'),
                  ],
                ),
                if (detail.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(
                    detail,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AtText.small.copyWith(
                      fontSize: 13,
                      height: 1.35,
                      color: quiet ? AtColors.mu : AtColors.ink2,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (trailing.isNotEmpty) ...[
            const SizedBox(width: AtSpace.space3),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              mainAxisSize: MainAxisSize.min,
              spacing: AtSpace.space1,
              children: trailing,
            ),
          ],
        ],
      ),
    );
    final hold = onHold;
    if (hold != null) return HoldName(label: label, onTap: onTap, onOpen: hold, child: row);
    return Semantics(
      button: true,
      label: label,
      onTap: onTap,
      excludeSemantics: true,
      child: Pressable(onTap: onTap, child: row),
    );
  }
}

class _AgentRow extends StatelessWidget {
  const _AgentRow({
    required this.pane,
    required this.number,
    required this.stale,
    required this.join,
    required this.onTap,
    this.onHold,
  });

  final Pane pane;
  final String number;
  final bool stale;

  /// When this agent joined as a lead's worker and still takes decision AE's
  /// light (decision BG); null once it has settled.
  final DateTime? join;

  final VoidCallback onTap;
  final VoidCallback? onHold;

  @override
  Widget build(BuildContext context) {
    final agent = pane.agent!;
    final status = pane.shown!;
    final name = '${agent.harness.name} $number';
    final word = stale ? 'last seen ${status.word}' : status.word;
    final subagents = !stale && pane.subagents > 0 ? subagentCount(pane.subagents) : null;
    final blocked = !stale && status == AgentStatus.blocked;
    final row = _Row(
      label: [name, 'tab ${pane.tab}', pane.displayTitle, word, ?subagents].join(', '),
      tile: AgentTile(pane: pane, stale: stale, size: 40, glyph: 20),
      name: name,
      tab: pane.tab,
      detail: pane.displayTitle,
      quiet: pane.title.trim().isEmpty || status == AgentStatus.idle,
      onTap: onTap,
      onHold: onHold,
      trailing: [
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            StatusDot(
              blocked: blocked,
              hollow: stale,
              hollowColor: AtColors.mu,
              color: switch (status) {
                AgentStatus.working => AtColors.stWorking,
                AgentStatus.done => AtColors.stDone,
                _ => AtColors.stIdle,
              },
            ),
            const SizedBox(width: 6),
            Lbl(word, color: blocked ? AtColors.ink : null),
          ],
        ),
        if (subagents != null) Lbl(subagents, color: AtColors.stWorking),
      ],
    );
    final at = join;
    if (at == null) return row;
    return RowLight(
      key: ValueKey('join-${pane.id}-${at.millisecondsSinceEpoch}'),
      reveal: false,
      builder: (_) => row,
    );
  }
}

class _ShellRow extends StatelessWidget {
  const _ShellRow({required this.pane, required this.folder, required this.onTap});

  final Pane pane;

  /// herdr tells the app a workspace's folder, not each shell's.
  final String folder;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => _Row(
        label: ['shell', 'tab ${pane.tab}', if (folder.isNotEmpty) folder].join(', '),
        tile: Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(border: Border.all(color: AtColors.line)),
          child: const Center(child: Glyph(GlyphShape.shell, size: 20, color: AtColors.dim)),
        ),
        name: 'shell',
        tab: pane.tab,
        detail: folder,
        quiet: true,
        onTap: onTap,
      );
}
