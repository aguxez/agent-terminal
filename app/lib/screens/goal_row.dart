/// A goal's row in its workspace (decision CH): its number, title, one muted
/// line, and the state's dot.
library;

import 'package:flutter/widgets.dart';

import '../design/motion.dart';
import '../design/style.dart';
import '../design/tokens.dart';
import '../state/workspace_goals.dart';
import 'focus_ring.dart';

export '../state/workspace_goals.dart' show GoalRowData, GoalRowState, goalRowLine;

class GoalRow extends StatelessWidget {
  const GoalRow({required this.goal, required this.onTap, this.lit = false, super.key});

  final GoalRowData goal;
  final VoidCallback onTap;

  /// A goal just sent lights once (decision AE).
  final bool lit;

  @override
  Widget build(BuildContext context) {
    final line = goalRowLine(goal);
    final unread = goal.unread > 0 ? '${goal.unread} new' : null;
    Widget row(double light) => Container(
          constraints: const BoxConstraints(minHeight: AtSizes.rowMin),
          padding: const EdgeInsets.symmetric(horizontal: AtSpace.edgeSheet, vertical: AtSpace.space3),
          decoration: BoxDecoration(
            color: AtColors.tile.withValues(alpha: light),
            border: Border(bottom: BorderSide(color: AtColors.line)),
          ),
          child: Row(
            children: [
              SizedBox(width: 36, child: Lbl('#${goal.id}')),
              const SizedBox(width: AtSpace.space2),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      goal.title,
                      style: AtText.ui.copyWith(color: goal.state == GoalRowState.finished ? AtColors.mu : AtColors.ink),
                    ),
                    const SizedBox(height: AtSpace.space1),
                    Lbl(line),
                  ],
                ),
              ),
              const SizedBox(width: AtSpace.space2),
              if (unread != null) ...[Lbl(unread), const SizedBox(width: AtSpace.space2)],
              StatusDot(
                blocked: goal.state == GoalRowState.needsYou,
                color: switch (goal.state) {
                  GoalRowState.working => AtColors.stWorking,
                  GoalRowState.finished => AtColors.stDone,
                  GoalRowState.failed => AtColors.stFailed,
                  GoalRowState.canceled => AtColors.stIdle,
                  GoalRowState.needsYou => AtColors.need,
                },
              ),
            ],
          ),
        );
    return Semantics(
      container: true,
      button: true,
      label: ['goal ${goal.id}', goal.title, goal.state.word, line, ?unread].join(', '),
      onTap: onTap,
      excludeSemantics: true,
      child: FocusRing(
        onActivate: onTap,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          onTap: onTap,
          child: lit ? LightOnce(reveal: true, builder: row) : row(0),
        ),
      ),
    );
  }
}
