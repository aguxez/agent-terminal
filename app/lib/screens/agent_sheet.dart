/// The agent sheet: who needs you, what it asks, and one tap to answer it.
library;

import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import 'question_controls.dart';

class AgentSheet extends StatelessWidget {
  const AgentSheet({
    required this.state,
    required this.pane,
    required this.onAnswer,
    required this.onOpenTerminal,
    super.key,
  });

  final AppState state;
  final Pane pane;
  final void Function(Answer) onAnswer;
  final VoidCallback onOpenTerminal;

  @override
  Widget build(BuildContext context) => SheetSurface(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 6, AtSpace.edgeSheet, AtSpace.space5),
        child: AgentSheetBody(state: state, pane: pane, onAnswer: onAnswer, onOpenTerminal: onOpenTerminal),
      );
}

/// What the agent sheet holds, without the paper: the workspace drawer swaps
/// it in on its own paper.
class AgentSheetBody extends StatelessWidget {
  const AgentSheetBody({
    required this.state,
    required this.pane,
    required this.onAnswer,
    required this.onOpenTerminal,
    this.onBack,
    super.key,
  });

  final AppState state;
  final Pane pane;
  final void Function(Answer) onAnswer;
  final VoidCallback onOpenTerminal;

  /// Opened from a workspace drawer: `‹` before the path returns to it.
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) {
    final agent = pane.agent;
    final stale = state.connection == Connection.offline ||
        state.connection == Connection.reconnecting;
    final question = state.questionFor(pane.id);
    final blocked = question != null && agent?.status == AgentStatus.blocked && !stale;
    final secret = blocked && question.kind is SecretQuestion;
    final running = !stale && pane.subagents > 0 ? ' · ${subagentCount(pane.subagents)} running' : '';
    final word = stale
        ? 'LAST SEEN · ${(agent?.status ?? AgentStatus.idle).word.toUpperCase()}'
        : '${agent?.status.word ?? 'shell'}$running'.toUpperCase();

    final back = onBack;
    final workspace = state.workspaceOf(pane.id)?.label ?? 'workspace';
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            if (back != null)
              Semantics(
                button: true,
                label: 'Back to $workspace',
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: back,
                  child: const SizedBox(
                    width: AtSizes.hit,
                    height: AtSizes.hit,
                    child: Center(child: Glyph(GlyphShape.back, size: 18, color: AtColors.ink)),
                  ),
                ),
              ),
            AgentLogo(agent?.harness.name ?? 'shell', size: 26),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                panePath(state, pane),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AtText.label.copyWith(color: AtColors.mu, fontSize: 12.5),
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        Text(pane.displayTitle, style: AtText.display),
        const SizedBox(height: 8),
        Row(
          children: [
            StatusDot(
              blocked: !stale && agent?.status == AgentStatus.blocked,
              hollow: stale,
              hollowColor: AtColors.mu,
              color: switch (agent?.status) {
                AgentStatus.working => AtColors.stWorking,
                AgentStatus.done => AtColors.stDone,
                _ => AtColors.stIdle,
              },
            ),
            const SizedBox(width: 6),
            Text(
              word,
              style: AtText.label.copyWith(
                color: stale ? AtColors.mu : AtColors.ink,
                letterSpacing: 0.21,
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        if (blocked)
          QuestionControls(
            question: question,
            agent: agent?.harness.name ?? 'the agent',
            onAnswer: onAnswer,
            typeSecret: false,
          )
        else
          const SizedBox(height: 12),
        const SizedBox(height: AtSpace.space4),
        // Decision Y: a secret is typed in the terminal, so opening it is the answer.
        AtButton(
          label: secret ? 'Type it' : 'Open terminal',
          look: blocked && !secret ? ButtonLook.ghost : ButtonLook.primary,
          onPressed: stale ? null : onOpenTerminal,
        ),
      ],
    );
  }
}

/// Home with a sheet over it: the shape both the app and the screenshot test use.
class AgentSheetScaffold extends StatelessWidget {
  const AgentSheetScaffold({
    required this.background,
    required this.sheet,
    super.key,
  });

  final Widget background;
  final Widget sheet;

  @override
  Widget build(BuildContext context) => Stack(
        children: [
          Positioned.fill(child: background),
          const Positioned.fill(child: ColoredBox(color: AtColors.scrim)),
          Align(alignment: Alignment.bottomCenter, child: sheet),
        ],
      );
}
