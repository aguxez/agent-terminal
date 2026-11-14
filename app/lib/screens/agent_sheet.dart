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
  Widget build(BuildContext context) {
    // A reply is typed here too: the sheet rides on the keyboard, and what is
    // left of the screen bounds it so the question gives way, not the field.
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    final room = MediaQuery.sizeOf(context).height - keyboard - MediaQuery.viewPaddingOf(context).top - 80;
    return Padding(
      padding: EdgeInsets.only(bottom: keyboard),
      child: SheetSurface(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 6, AtSpace.edgeSheet, AtSpace.space5),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: room),
          child: _AgentSheetBody(state: state, pane: pane, onAnswer: onAnswer, onOpenTerminal: onOpenTerminal),
        ),
      ),
    );
  }
}

class _AgentSheetBody extends StatelessWidget {
  const _AgentSheetBody({
    required this.state,
    required this.pane,
    required this.onAnswer,
    required this.onOpenTerminal,
  });

  final AppState state;
  final Pane pane;
  final void Function(Answer) onAnswer;
  final VoidCallback onOpenTerminal;

  @override
  Widget build(BuildContext context) {
    final agent = pane.agent;
    final stale = state.connection == Connection.offline ||
        state.connection == Connection.reconnecting;
    final question = state.questionFor(pane.id);
    final shown = pane.shown;
    final blocked = question != null && shown == AgentStatus.blocked && !stale;
    final secret = blocked && question.kind is SecretQuestion;
    final running = !stale && pane.subagents > 0 ? ' · ${subagentCount(pane.subagents)} running' : '';
    final word = stale
        ? 'LAST SEEN · ${(shown ?? AgentStatus.idle).word.toUpperCase()}'
        : '${shown?.word ?? 'shell'}$running'.toUpperCase();

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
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
              blocked: !stale && shown == AgentStatus.blocked,
              hollow: stale,
              hollowColor: AtColors.mu,
              color: switch (shown) {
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
          Flexible(
            child: QuestionControls(
              question: question,
              agent: agent?.harness.name ?? 'the agent',
              onAnswer: onAnswer,
              typeSecret: false,
            ),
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
