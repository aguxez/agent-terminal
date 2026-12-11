/// What a goal's unfolded head holds (decision CS): the lead's terminal and
/// the held close.
library;

import 'package:material_ui/material_ui.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import '../proto/messages.dart';
import 'hold_to_confirm.dart';
import 'menu_parts.dart' show MenuNote;

class GoalActions extends StatelessWidget {
  const GoalActions({required this.state, required this.goal, required this.onClose, this.onTerminal, super.key});

  final AppState state;
  final ChannelGoal goal;

  /// Asks the host to close the goal.
  final VoidCallback onClose;

  /// Opens the lead's terminal (decision BY); null while it has none.
  final VoidCallback? onTerminal;

  @override
  Widget build(BuildContext context) {
    final id = goal.id;
    final close = state.closes[id];
    final busy = close != null && close.failure == null;
    // This phone's own close draws the goal canceled at once.
    final over = !busy && goal.isFinished;
    final live = state.connection == Connection.live;
    final failure = close?.failure;
    final terminal = onTerminal;
    return Padding(
      padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 0, AtSpace.edgeSheet, AtSpace.space4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (terminal != null) ...[
                Expanded(child: AtButton(label: 'Open terminal', look: ButtonLook.ghost, onPressed: terminal)),
                const SizedBox(width: AtSpace.space2),
              ],
              Expanded(
                child: HoldToConfirm(
                  label: 'Hold to close goal',
                  armedLabel: 'Press again to close',
                  busyLabel: busy ? 'closing …' : null,
                  semanticsSuffix: '#$id',
                  onCommit: over || !live ? null : onClose,
                ),
              ),
            ],
          ),
          const SizedBox(height: AtSpace.space2),
          Lbl(over ? '// #$id is already ${taskWord(goal.state)}' : "// its lead stops. can't be undone.", maxLines: 2),
          if (failure != null) ...[
            MenuNote("// #$id wasn't closed", alert: true),
            const SizedBox(height: AtSpace.space2),
            CodeTile(failure),
          ] else if (!live && !busy)
            MenuNote('// reconnecting to ${state.host}', ring: true),
        ],
      ),
    );
  }
}
