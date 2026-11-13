/// The agent menu: options for one agent, opened by holding its icon on Home.
/// Terminate is the only one for now (Open Design decision W).
library;

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import 'menu_parts.dart';
import 'slide_to_confirm.dart';

class AgentMenu extends StatefulWidget {
  const AgentMenu({
    required this.state,
    required this.pane,
    required this.name,
    required this.path,
    required this.onTerminate,
    super.key,
  });

  final AppState state;

  /// The pane as the menu opened on it: once terminated it leaves the fleet,
  /// and the menu still has to say which agent went.
  final Pane pane;

  /// `hermes 01`.
  final String name;

  /// `screens › tab 1 › hermes 01`.
  final String path;
  final VoidCallback onTerminate;

  /// How long `✓ hermes 01 terminated` stays before the menu closes.
  static const doneHold = Duration(milliseconds: 900);

  @override
  State<AgentMenu> createState() => _AgentMenuState();
}

class _AgentMenuState extends State<AgentMenu> {
  bool _confirm = false;
  Timer? _closing;

  Termination? get _termination {
    final termination = widget.state.termination;
    return termination?.pane == widget.pane.id ? termination : null;
  }

  @override
  void didUpdateWidget(AgentMenu old) {
    super.didUpdateWidget(old);
    if (_termination is TerminateDone && _closing == null) {
      _closing = Timer(AgentMenu.doneHold, () {
        if (mounted) Navigator.of(context).maybePop();
      });
    }
  }

  @override
  void dispose() {
    _closing?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final busy = _termination is TerminateSent;
    return PopScope(
      // Back on the confirm returns to the options; nothing leaves while herdr works.
      canPop: !busy && (!_confirm || _termination is TerminateDone),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !busy && _confirm) setState(() => _confirm = false);
      },
      child: SheetSurface(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 6, AtSpace.edgeSheet, AtSpace.space5),
        child: BlurIn(key: ValueKey(_confirm), child: _confirm ? _confirmLevel() : _menu()),
      ),
    );
  }

  bool get _stale => widget.state.connection != Connection.live;

  Widget _menu() {
    final kind = widget.pane.agent?.harness.name ?? 'agent';
    final host = widget.state.host;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Row(
            children: [
              AgentLogo(kind, size: 26),
              const SizedBox(width: 10),
              Expanded(child: Lbl(widget.path)),
            ],
          ),
        ),
        MenuRows(
          children: [
            MenuRow(
              name: 'Terminate',
              detail: 'stops $kind and closes its pane',
              action: '›',
              semanticsLabel: 'Terminate ${widget.name}',
              onTap: _stale ? null : () => setState(() => _confirm = true),
            ),
          ],
        ),
        if (widget.state.connection == Connection.offline)
          MenuNote('// $host is offline, so nothing can be terminated'),
        if (widget.state.connection == Connection.reconnecting ||
            widget.state.connection == Connection.connecting)
          MenuNote('// reconnecting to $host', ring: true),
      ],
    );
  }

  Widget _confirmLevel() {
    final termination = _termination;
    final busy = termination is TerminateSent;
    final working = widget.pane.agent?.status == AgentStatus.working;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Transform.translate(
          // the back control's hit area hangs into the edge, its glyph lines up with the text
          offset: const Offset(-12, 0),
          child: Row(
            children: [
              Semantics(
                button: true,
                label: 'Back to options',
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: busy || termination is TerminateDone ? null : () => setState(() => _confirm = false),
                  child: SizedBox(
                    width: AtSizes.hit,
                    height: AtSizes.hit,
                    child: Center(
                      child: Glyph(GlyphShape.back, size: 18, color: busy ? AtColors.mu : AtColors.ink),
                    ),
                  ),
                ),
              ),
              Expanded(child: Lbl(widget.path, maxLines: 1)),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Text('Terminate ${widget.name}?', style: AtText.display),
        const SizedBox(height: 6),
        Text(
          "// ${working ? 'it stops mid-task and ' : ''}its pane closes on ${widget.state.host}. this can't be undone.",
          style: AtText.label,
        ),
        const SizedBox(height: AtSpace.space5),
        if (termination is TerminateDone)
          BlurIn(child: _Done(name: termination.name))
        else
          SlideToConfirm(
            label: 'slide to terminate',
            busyLabel: 'terminating …',
            semanticsLabel: 'Terminate ${widget.name}',
            committed: busy,
            enabled: !_stale,
            onCommit: widget.onTerminate,
          ),
        if (termination is TerminateRefused) ...[
          MenuNote("// ${termination.name} wasn't terminated", alert: true),
          const SizedBox(height: AtSpace.space2),
          CodeTile(termination.reason),
        ] else if (_stale && !busy)
          MenuNote('// reconnecting to ${widget.state.host}', ring: true),
      ],
    );
  }
}

class _Done extends StatelessWidget {
  const _Done({required this.name});

  final String name;

  @override
  Widget build(BuildContext context) => Semantics(
        liveRegion: true,
        child: SizedBox(
          height: 56,
          child: Row(
            children: [
              Text('✓', style: AtText.mono.copyWith(fontSize: 15, color: AtColors.ink)),
              const SizedBox(width: 8),
              Text('$name terminated', style: AtText.ui),
            ],
          ),
        ),
      );
}
