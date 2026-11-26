/// A goal's calm thread (decisions BX, BY): the lead's read-back with Looks
/// right and Change, the one line it rests on while nothing needs you, the
/// `details` fold that keeps the rest, stalled, and the receipt.
library;

import 'package:material_ui/material_ui.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/goal_terms.dart';

/// Whether [goal]'s thread rests: sent with terms, its read-back agreed, and
/// not failed or canceled. A goal sent before terms keeps today's thread.
bool goalRests(ChannelGoal goal) =>
    goal.terms != null &&
    goal.readback?.agreed != null &&
    goal.state != TaskState.failed &&
    goal.state != TaskState.canceled;

/// The read-back still waits for the person.
bool readBackWaits(ChannelGoal goal) =>
    goal.terms != null && goal.readback != null && goal.readback?.agreed == null && !goal.isFinished;

/// The goal's state word, with stalled over working (decision BY).
String goalWord(ChannelGoal goal, String Function(TaskState) word) => goal.stalled ? 'stalled' : word(goal.state);

/// The state its dot draws: a stalled goal takes the failed red.
TaskState goalDotState(ChannelGoal goal) => goal.stalled ? TaskState.failed : goal.state;

/// The one line under a stalled goal's line in the channel.
String stalledLine(String lead) => '${lead.isEmpty ? 'its lead' : lead} stopped without finishing';

/// The line a working goal rests on.
String restLine(GoalTerms terms) => switch (terms.back) {
      final back? => 'Nothing needs you. Back at ${clockOf(DateTime.fromMillisecondsSinceEpoch(back * 1000))}.',
      null => 'Nothing needs you.',
    };

/// Looks right and Change, under the lead's read-back.
class ReadBackAnswers extends StatelessWidget {
  const ReadBackAnswers({super.key, required this.onAgree, required this.onChange});

  final VoidCallback? onAgree;
  final VoidCallback onChange;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 12, left: 48),
        child: Row(
          children: [
            Expanded(child: AtButton(label: 'Change', look: ButtonLook.ghost, small: true, onPressed: onChange)),
            const SizedBox(width: 8),
            Expanded(child: AtButton(label: 'Looks right', small: true, onPressed: onAgree)),
          ],
        ),
      );
}

/// The line the thread rests on; stalled, the lead's stop and the way to its
/// terminal.
class RestLine extends StatelessWidget {
  const RestLine({super.key, required this.text, this.onTerminal});

  final String text;

  /// Stalled only: opens the lead's terminal.
  final VoidCallback? onTerminal;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: AtSpace.space6, bottom: AtSpace.space2),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(text, style: AtText.title.copyWith(fontWeight: FontWeight.w300, height: 1.3, color: AtColors.ink)),
            if (onTerminal case final open?) ...[
              const SizedBox(height: 16),
              AtButton(label: 'Open the terminal', look: ButtonLook.ghost, onPressed: open),
            ],
          ],
        ),
      );
}

/// A fold's toggle: `details` or the agreed read-back, with its chevron.
class CalmFold extends StatelessWidget {
  const CalmFold({super.key, required this.open, required this.onTap, required this.child, required this.label});

  final bool open;
  final VoidCallback onTap;
  final Widget child;
  final String label;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        expanded: open,
        label: label,
        excludeSemantics: true,
        child: Pressable(
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: AtSizes.hit),
            child: Row(
              children: [
                Flexible(child: child),
                const SizedBox(width: 6),
                AnimatedRotation(
                  turns: open ? 0.5 : 0,
                  duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : AtMotion.tExit,
                  curve: AtMotion.easeOut,
                  child: const Glyph(GlyphShape.chevronDown, size: 16, color: AtColors.mu),
                ),
              ],
            ),
          ),
        ),
      );
}

/// The agreed read-back folded to `agreed 10:13 · PR for my review · on the
/// branch`, its text under it once opened.
class AgreedReadBack extends StatelessWidget {
  const AgreedReadBack({
    super.key,
    required this.goal,
    required this.text,
    required this.open,
    required this.onTap,
  });

  final ChannelGoal goal;
  final String text;
  final bool open;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final at = goal.readback?.agreed;
    final terms = goal.terms;
    final words = [
      if (at != null) clockOf(DateTime.fromMillisecondsSinceEpoch(at * 1000)),
      if (terms != null) ...termsCaption(terms).split(' · ').take(2),
    ].join(' · ');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        CalmFold(
          open: open,
          onTap: onTap,
          label: 'agreed $words: ${open ? 'fold' : 'reread'} the read-back',
          child: Text.rich(
            TextSpan(children: [
              TextSpan(text: 'agreed  ', style: AtText.monoSmall.copyWith(color: AtColors.mu)),
              TextSpan(text: words, style: AtText.monoSmall.copyWith(color: AtColors.inkSoft)),
            ]),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        if (open)
          Padding(
            padding: const EdgeInsets.only(left: 64, bottom: 10),
            child: Text(text, style: AtText.small.copyWith(color: AtColors.inkSoft)),
          ),
      ],
    );
  }
}

/// One of the receipt's checks: what holds, and the fact under it.
typedef ReceiptCheck = ({String line, String? fact});

/// The receipt's outcome: the pull request as done means it, else the goal's
/// own result line.
String receiptOutcome(ChannelGoal goal) {
  final pr = goal.receipt?.pr;
  final done = goal.terms?.done;
  if (pr != null) {
    return switch (pr.state) {
      PullState.merged => 'PR #${pr.number} is merged.',
      PullState.draft => 'PR #${pr.number} is a draft, ready for you to pick up.',
      PullState.open => 'PR #${pr.number} is ready for your review.',
      PullState.closed => 'PR #${pr.number} is closed.',
    };
  }
  if (done == DoneMeans.report) return 'The report is ready.';
  final result = goal.result?.trim();
  return result == null || result.isEmpty ? 'Done.' : result;
}

/// The checks the host found, in the design's order; one it could not find
/// is left out.
List<ReceiptCheck> receiptChecks(ChannelGoal goal) {
  final receipt = goal.receipt;
  if (receipt == null) return const [];
  final diff = switch (receipt.diff) {
    final diff? => '${diff.files} ${diff.files == 1 ? 'file' : 'files'} · +${diff.added} −${diff.removed}',
    null => null,
  };
  final commit = receipt.commit;
  final short = commit == null ? null : (commit.length > 7 ? commit.substring(0, 7) : commit);
  final change = [?short, ?diff].join(' · ');
  final merged = receipt.pr?.state == PullState.merged || commit != null;
  return [
    if (merged)
      (line: 'Merged into main', fact: change.isEmpty ? null : change)
    else if (receipt.pr != null || diff != null)
      (line: 'Not merged: it waits for you', fact: diff),
    if (receipt.tests case final tests?)
      switch (tests) {
        Checks.passed => (line: 'Tests pass', fact: null),
        Checks.failed => (line: 'Tests failed', fact: null),
        Checks.none => (line: 'No tests ran', fact: 'the repo has no test command'),
      },
  ];
}

/// A finished goal's receipt: the outcome first, then the checks.
class ReceiptCard extends StatelessWidget {
  const ReceiptCard({super.key, required this.goal, this.onOpenPr});

  final ChannelGoal goal;
  final VoidCallback? onOpenPr;

  @override
  Widget build(BuildContext context) {
    final checks = receiptChecks(goal);
    final pr = goal.receipt?.pr;
    return Semantics(
      container: true,
      label: 'Receipt for goal ${goal.id}',
      child: Container(
        margin: const EdgeInsets.only(top: AtSpace.space4),
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
        color: AtColors.tile,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(receiptOutcome(goal), style: AtText.ui.copyWith(fontSize: AtType.textLg, height: 1.4, color: AtColors.ink)),
            if (checks.isNotEmpty) const SizedBox(height: 10),
            for (final check in checks)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 1),
                      child: Glyph(
                        check.line.startsWith('Tests failed') ? GlyphShape.close : GlyphShape.check,
                        size: 18,
                        color: check.line.startsWith('Tests failed') ? AtColors.stFailed : AtColors.stDone,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(check.line, style: AtText.ui.copyWith(height: 1.4, color: AtColors.ink)),
                          if (check.fact case final fact?)
                            Padding(padding: const EdgeInsets.only(top: 2), child: Text(fact, style: AtText.label)),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            if (pr != null && onOpenPr != null) ...[
              const SizedBox(height: 10),
              AtButton(label: 'Open PR #${pr.number}', look: ButtonLook.ghost, onPressed: onOpenPr),
            ],
          ],
        ),
      ),
    );
  }
}
