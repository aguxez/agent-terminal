/// The workspace drawer: every agent in a workspace as a named row, so
/// several of one kind stay apart. Opened by tapping a workspace row on Home.
library;

import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import 'agent_sheet.dart';
import 'home.dart';
import 'menu_parts.dart';

class WorkspaceDrawer extends StatefulWidget {
  const WorkspaceDrawer({
    required this.state,
    required this.workspace,
    required this.onPick,
    required this.onLeave,
    required this.onAnswer,
    required this.onOpenTerminal,
    super.key,
  });

  final AppState state;
  final Workspace workspace;

  /// An agent's sheet took the drawer's place; [onLeave] when it gives it back.
  final ValueChanged<Pane> onPick;
  final VoidCallback onLeave;
  final void Function(Pane, Answer) onAnswer;

  /// An agent's Open terminal, or a shell row.
  final ValueChanged<Pane> onOpenTerminal;

  @override
  State<WorkspaceDrawer> createState() => _WorkspaceDrawerState();
}

/// Back returns from an agent to the drawer; a tap outside or a drag down
/// closes everything. The scrim pops through the same [PopScope] as Back,
/// so a pop that follows a finger lifted outside the sheet is the scrim's.
class _WorkspaceDrawerState extends State<WorkspaceDrawer> {
  /// The agent whose sheet stands in for the drawer.
  String? _open;

  /// Opening shows the drawer as it is; only a swap fades in from a blur.
  bool _swapped = false;

  /// A finger just lifted outside the sheet; cleared once that event is done.
  bool _outsideUp = false;

  @override
  void initState() {
    super.initState();
    GestureBinding.instance.pointerRouter.addGlobalRoute(_onPointer);
  }

  @override
  void dispose() {
    GestureBinding.instance.pointerRouter.removeGlobalRoute(_onPointer);
    super.dispose();
  }

  void _onPointer(PointerEvent event) {
    if (event is! PointerUpEvent) return;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;
    if (box.paintBounds.contains(box.globalToLocal(event.position))) return;
    // The scrim's pop runs in this event's microtasks; a timer comes after them.
    _outsideUp = true;
    Timer.run(() => _outsideUp = false);
  }

  bool get _stale =>
      widget.state.connection == Connection.offline || widget.state.connection == Connection.reconnecting;

  /// The open agent, while it is still in this workspace.
  Pane? get _pane {
    final id = _open;
    if (id == null) return null;
    for (final pane in widget.workspace.panes) {
      if (pane.id == id) return pane;
    }
    return null;
  }

  void _pick(Pane pane) {
    setState(() {
      _open = pane.id;
      _swapped = true;
    });
    widget.onPick(pane);
  }

  void _back() {
    if (_open == null) return;
    setState(() => _open = null);
    widget.onLeave();
  }

  @override
  Widget build(BuildContext context) {
    final pane = _pane;
    final still = MediaQuery.disableAnimationsOf(context);
    final Widget body = pane == null
        ? _list(context)
        : AgentSheetBody(
            state: widget.state,
            pane: pane,
            onBack: _back,
            onAnswer: (answer) {
              widget.onAnswer(pane, answer);
              _back();
            },
            onOpenTerminal: () => widget.onOpenTerminal(pane),
          );
    return PopScope(
      canPop: pane == null,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_outsideUp) {
          Navigator.of(context).pop();
        } else {
          _back();
        }
      },
      child: SheetSurface(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 6, AtSpace.edgeSheet, AtSpace.space5),
        // The top edge settles to the new height while the content comes out of a blur.
        child: AnimatedSize(
          duration: still ? Duration.zero : AtMotion.tEnter,
          curve: AtMotion.easeOut,
          alignment: Alignment.topCenter,
          child: _swapped ? BlurIn(key: ValueKey(pane?.id), child: body) : body,
        ),
      ),
    );
  }

  Widget _list(BuildContext context) {
    final workspace = widget.workspace;
    final agents = agentsOf(workspace);
    final shells = [...workspace.panes.where((p) => p.agent == null)];
    final numbers = agentNumbers(widget.state);
    final path = workspace.path;
    final folder = path == null ? '' : shortFolder(path);
    final tally = [
      if (agents.isNotEmpty) '${agents.length} agent${agents.length == 1 ? '' : 's'}',
      if (shells.isNotEmpty) '${shells.length} shell${shells.length == 1 ? '' : 's'}',
    ].join(' · ');
    final state = widget.state;
    return Semantics(
      label: tally.isEmpty ? workspace.label : '${workspace.label}, $tally',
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
                      onTap: () => _pick(pane),
                    ),
                  for (final pane in shells)
                    _ShellRow(pane: pane, folder: folder, onTap: () => widget.onOpenTerminal(pane)),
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
    this.trailing = const [],
  });

  final String label;
  final Widget tile;
  final String name;
  final int tab;
  final String detail;
  final bool quiet;
  final VoidCallback onTap;
  final List<Widget> trailing;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: label,
        onTap: onTap,
        excludeSemantics: true,
        child: Pressable(
          onTap: onTap,
          child: Container(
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
          ),
        ),
      );
}

class _AgentRow extends StatelessWidget {
  const _AgentRow({required this.pane, required this.number, required this.stale, required this.onTap});

  final Pane pane;
  final String number;
  final bool stale;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final agent = pane.agent!;
    final status = agent.status;
    final name = '${agent.harness.name} $number';
    final word = stale ? 'last seen ${status.word}' : status.word;
    final subagents = !stale && pane.subagents > 0 ? subagentCount(pane.subagents) : null;
    final blocked = !stale && status == AgentStatus.blocked;
    return _Row(
      label: [name, 'tab ${pane.tab}', pane.displayTitle, word, ?subagents].join(', '),
      tile: AgentTile(pane: pane, stale: stale, size: 40, glyph: 20),
      name: name,
      tab: pane.tab,
      detail: pane.displayTitle,
      quiet: pane.title.trim().isEmpty || status == AgentStatus.idle,
      onTap: onTap,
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
