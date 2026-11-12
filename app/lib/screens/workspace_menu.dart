/// The workspace menu: the folder, and the agents the host can start in it.
/// Opened by holding a workspace name on Home.
library;

import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import 'menu_parts.dart';

class WorkspaceMenu extends StatefulWidget {
  const WorkspaceMenu({
    required this.state,
    required this.workspace,
    required this.onStart,
    this.startedPane,
    super.key,
  });

  final AppState state;
  final Workspace workspace;

  /// Asks the host to start one of its launchers; does nothing when it cannot.
  final void Function(Launcher) onStart;

  /// The pane the host answered with; the menu closes on it so the app can
  /// open that terminal.
  final String? startedPane;

  @override
  State<WorkspaceMenu> createState() => _WorkspaceMenuState();
}

class _WorkspaceMenuState extends State<WorkspaceMenu> {
  int _level = 1;

  @override
  void didUpdateWidget(WorkspaceMenu old) {
    super.didUpdateWidget(old);
    final pane = widget.startedPane;
    if (pane == null || pane == old.startedPane || !mounted) return;
    // Pop after this build: the sheet arrives with the answer, not during it.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).pop(pane);
    });
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      // Back on the Agents list returns to the menu; on the menu it closes.
      canPop: _level == 1,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _level == 2) setState(() => _level = 1);
      },
      child: SheetSurface(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 6, AtSpace.edgeSheet, AtSpace.space5),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.6),
          child: SingleChildScrollView(
            child: BlurIn(key: ValueKey(_level), child: _level == 1 ? _menu() : _agents()),
          ),
        ),
      ),
    );
  }

  Widget _menu() {
    final count = widget.state.launchers.length;
    final path = widget.workspace.path;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (path != null) Lbl(shortFolder(path)),
        MenuRows(
          children: [
            MenuRow(
              name: 'Agents',
              detail: '$count registered',
              action: '›',
              semanticsLabel: 'Agents, $count registered',
              onTap: () => setState(() => _level = 2),
            ),
          ],
        ),
      ],
    );
  }

  Widget _agents() {
    final state = widget.state;
    final starting = state.starting;
    final canStart = state.connection == Connection.live && starting == null;
    final path = widget.workspace.path;
    final failure = state.startFailure;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Semantics(
              button: true,
              label: 'Back to ${widget.workspace.label}',
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: starting == null ? () => setState(() => _level = 1) : null,
                child: SizedBox(
                  width: AtSizes.hit,
                  height: AtSizes.hit,
                  child: Center(
                    child: Glyph(
                      GlyphShape.back,
                      size: 18,
                      color: starting == null ? AtColors.ink : AtColors.mu,
                    ),
                  ),
                ),
              ),
            ),
            if (path != null)
              Expanded(
                child: Lbl(shortFolder(path), color: starting == null ? null : AtColors.mu),
              ),
          ],
        ),
        const SizedBox(height: 8),
        Text('Agents', style: AtText.display),
        const SizedBox(height: 18),
        if (state.launchers.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Lbl('// ${state.host} offers no agents'),
          )
        else
          MenuRows(
            children: [
              for (final launcher in state.launchers)
                MenuRow(
                  leading: AgentLogo(
                    launcher.kind,
                    size: 22,
                    color: canStart ? AtColors.ink : AtColors.mu,
                  ),
                  name: launcher.kind,
                  detail: launcher.command,
                  action: starting?.kind == launcher.kind ? 'starting …' : 'start',
                  semanticsLabel: 'Start ${launcher.kind} in ${widget.workspace.label}',
                  onTap: canStart ? () => widget.onStart(launcher) : null,
                ),
            ],
          ),
        if (state.connection == Connection.offline)
          MenuNote('// ${state.host} is offline, so nothing can start'),
        if (state.connection == Connection.reconnecting || state.connection == Connection.connecting)
          MenuNote('// reconnecting to ${state.host}', ring: true),
        if (failure != null) ...[
          MenuNote("// ${failure.kind} didn't start", alert: true),
          const SizedBox(height: AtSpace.space2),
          CodeTile(failure.reason),
        ],
      ],
    );
  }
}
