/// The workspace menu: the folder, and the agents the host can start in it.
/// Opened by holding a workspace name on Home.
library;

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import 'menu_parts.dart';
import 'slide_to_confirm.dart';

class WorkspaceMenu extends StatefulWidget {
  const WorkspaceMenu({
    required this.state,
    required this.workspace,
    required this.onStart,
    this.startedPane,
    required this.onClose,
    super.key,
  });

  final AppState state;
  final VoidCallback onClose;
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
  Timer? _closing;

  WorkspaceClosure? get _closure {
    final closure = widget.state.workspaceClosure;
    return closure?.workspace == widget.workspace.id ? closure : null;
  }

  @override
  void dispose() {
    _closing?.cancel();
    super.dispose();
  }

  @override
  void didUpdateWidget(WorkspaceMenu old) {
    super.didUpdateWidget(old);
    if (_closure is CloseWorkspaceDone && _closing == null) {
      _closing = Timer(const Duration(milliseconds: 900), () {
        if (mounted) Navigator.of(context).maybePop();
      });
    }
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
      canPop: _closure is! CloseWorkspaceSent && (_level == 1 || _closure is CloseWorkspaceDone),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && _level != 1 && _closure is! CloseWorkspaceSent) setState(() => _level = 1);
      },
      child: SheetSurface(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 6, AtSpace.edgeSheet, AtSpace.space5),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.6),
          child: SingleChildScrollView(
            child: BlurIn(key: ValueKey(_level), child: _level == 1 ? _menu() : _level == 2 ? _agents() : _confirmClose()),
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
            MenuRow(
              name: 'Close workspace',
              detail: 'stops every agent and shell in it',
              action: '›',
              semanticsLabel: 'Close ${widget.workspace.label}',
              onTap: widget.state.connection == Connection.live ? () => setState(() => _level = 3) : null,
            ),
          ],
        ),
        if (widget.state.connection == Connection.offline)
          MenuNote('// ${widget.state.host} is offline, so nothing can be closed'),
        if (widget.state.connection == Connection.reconnecting || widget.state.connection == Connection.connecting)
          MenuNote('// reconnecting to ${widget.state.host}', ring: true),
      ],
    );
  }

  Widget _confirmClose() {
    final closure = _closure;
    final busy = closure is CloseWorkspaceSent;
    final done = closure is CloseWorkspaceDone;
    final live = widget.state.connection == Connection.live;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(children: [
          Semantics(button: true, label: 'Back to options', child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: busy || done ? null : () => setState(() => _level = 1),
            child: SizedBox(width: AtSizes.hit, height: AtSizes.hit,
              child: Center(child: Glyph(GlyphShape.back, size: 18, color: busy ? AtColors.mu : AtColors.ink))),
          )),
          if (widget.workspace.path != null) Expanded(child: Lbl(shortFolder(widget.workspace.path!), maxLines: 1)),
        ]),
        const SizedBox(height: 16),
        Text('Close ${widget.workspace.label}?', style: AtText.display),
        const SizedBox(height: 6),
        Text("// every agent and shell in this workspace stops on ${widget.state.host}. this can't be undone.", style: AtText.label),
        const SizedBox(height: AtSpace.space5),
        if (done)
          SizedBox(height: 56, child: Semantics(liveRegion: true, child: Row(children: [
            Text('✓', style: AtText.mono),
            const SizedBox(width: 8),
            Expanded(child: Text('${widget.workspace.label} closed', style: AtText.ui)),
          ])))
        else
          SlideToConfirm(label: 'slide to close', busyLabel: 'closing …',
            semanticsLabel: 'Close ${widget.workspace.label}', committed: busy, enabled: live,
            onCommit: widget.onClose),
        if (closure is CloseWorkspaceRefused) ...[
          MenuNote("// ${closure.name} wasn't closed", alert: true),
          const SizedBox(height: AtSpace.space2),
          CodeTile(closure.reason),
        ] else if (!live && !busy)
          MenuNote('// reconnecting to ${widget.state.host}', ring: true),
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
