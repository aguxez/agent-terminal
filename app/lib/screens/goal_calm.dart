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

/// The line under a resting goal's own while its hard-line question waits for
/// the check-back time (design `waiting`); null when none is parked.
String? parkedLine(ChannelGoal goal) {
  final ask = goal.hardline;
  if (ask == null || !ask.parked) return null;
  final until = ask.until;
  final when = until == null ? "when it's stuck" : clockOf(DateTime.fromMillisecondsSinceEpoch(until * 1000));
  return '1 question waits for $when';
}

/// Whether the goal's question is asked now: a hard line that is not parked.
bool hardLineAsks(ChannelGoal goal, String task) {
  final ask = goal.hardline;
  return ask != null && !ask.parked && ask.task == task;
}

/// Where the question's head says it waited: `held for 11:12` when the goal
/// asked at its check-back time.
String? heldFor(ChannelGoal goal) {
  final terms = goal.terms;
  final back = terms?.back;
  if (terms == null || terms.ask != AskWhen.atBack || back == null) return null;
  return 'held for ${clockOf(DateTime.fromMillisecondsSinceEpoch(back * 1000))}';
}

/// A task held on a hard line, asked now (design `stop`): who stopped, the
/// agent's own question, and Deny or Allow once.
class HardLineQuestion extends StatelessWidget {
  const HardLineQuestion({
    super.key,
    required this.name,
    required this.logo,
    required this.words,
    required this.held,
    required this.onDeny,
    required this.onAllowOnce,
    required this.goal,
    required this.kind,
    required this.onWiden,
  });

  final String name;
  final String logo;
  final String words;

  /// The goal's id and the refused line's kind, which name Widen's one grant.
  final String goal;
  final String kind;

  /// `held for 11:12`, when the question waited for the check-back time.
  final String? held;

  /// Null while the answer cannot be sent, and once one went.
  final VoidCallback? onDeny;
  final VoidCallback? onAllowOnce;
  final VoidCallback? onWiden;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(0, 10, 0, 12),
        child: Semantics(
          container: true,
          label: '$name asks: $words',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(color: AtColors.need, border: Border.all(color: AtColors.needInk)),
                    child: Center(child: AgentLogo(logo, size: 18, color: AtColors.needInk)),
                  ),
                  const SizedBox(width: 10),
                  Flexible(
                    child: Text.rich(
                      TextSpan(children: [
                        TextSpan(text: name, style: AtText.mono.copyWith(color: AtColors.ink)),
                        TextSpan(
                          text: ' · outside access${held == null ? '' : ' · $held'}',
                          style: AtText.label.copyWith(color: AtColors.mu),
                        ),
                      ]),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
              Padding(padding: const EdgeInsets.only(top: 10), child: Text(words, style: AtText.question)),
              if (held != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    "It waited for the time you said you'd look; the other tasks kept going and are done.",
                    style: AtText.small.copyWith(color: AtColors.mu),
                  ),
                ),
              SelectionContainer.disabled(
                child: Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Row(
                    children: [
                      Expanded(child: AtButton(label: 'Deny', look: ButtonLook.ghost, small: true, onPressed: onDeny)),
                      const SizedBox(width: 8),
                      Expanded(child: AtButton(label: 'Allow once', small: true, onPressed: onAllowOnce)),
                    ],
                  ),
                ),
              ),
              SelectionContainer.disabled(child: WidenFold(goal: goal, kind: kind, onWiden: onWiden)),
            ],
          ),
        ),
      );
}

/// Widen's one grant for a refused line (decision BX, #4163): the line lifted
/// for this goal until it closes. Off the branch is lifted by going full, short
/// of the hard lines, which is how Open Design's `stopwiden` words it.
({String title, String detail}) widenGrant(String kind, String goal) => switch (kind) {
      'off-branch' => (title: 'Full, short of the hard lines, for #$goal', detail: 'stops only at ${hardLines.join(' · ')}'),
      _ => (title: '${hardLineWords(kind)}, for #$goal', detail: 'until #$goal closes'),
    };

/// A hard line's kind as the person reads it: `force-push`, `merge to main`.
String hardLineWords(String kind) => switch (kind) {
      'force-push' => 'Force-push',
      'merge-to-main' => 'Merge to main',
      'delete-data' => 'Delete data',
      'production-or-secrets' => 'Production or secrets',
      'off-branch' => 'Off the branch',
      _ => kind,
    };

/// `Widen access for #38` under the question's answers (design `stopwiden`):
/// a tap unfolds the grant, a tap on the grant answers.
class WidenFold extends StatefulWidget {
  const WidenFold({super.key, required this.goal, required this.kind, required this.onWiden});

  final String goal;
  final String kind;

  /// Null while the answer cannot be sent, and once one went.
  final VoidCallback? onWiden;

  @override
  State<WidenFold> createState() => _WidenFoldState();
}

class _WidenFoldState extends State<WidenFold> {
  var _open = false;

  @override
  Widget build(BuildContext context) {
    final grant = widenGrant(widget.kind, widget.goal);
    final still = MediaQuery.disableAnimationsOf(context);
    final send = widget.onWiden;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Semantics(
            expanded: _open,
            child: AtButton(
              label: 'Widen access for #${widget.goal}',
              look: ButtonLook.ghost,
              small: true,
              onPressed: send == null ? null : () => setState(() => _open = !_open),
            ),
          ),
        ),
        if (_open && send != null)
          TweenAnimationBuilder<double>(
            tween: Tween(begin: 0, end: 1),
            duration: still ? Duration.zero : AtMotion.tEnter,
            curve: AtMotion.easeOut,
            builder: (context, t, child) => Opacity(opacity: t, child: Transform.translate(offset: Offset(0, -4 * (1 - t)), child: child)),
            child: Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Semantics(
                button: true,
                label: '${grant.title}, ${grant.detail}',
                excludeSemantics: true,
                child: Pressable(
                  onTap: send,
                  child: Container(
                    constraints: const BoxConstraints(minHeight: AtSizes.optH),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                    decoration: BoxDecoration(border: Border.all(color: AtColors.line)),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(grant.title, style: AtText.ui.copyWith(color: AtColors.ink, height: 1.3)),
                        const SizedBox(height: 2),
                        Text(grant.detail, style: AtText.label.copyWith(height: 1.4)),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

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
  const RestLine({super.key, required this.text, this.note, this.onTerminal});

  final String text;

  /// The quiet line under it: `1 question waits for 11:12`.
  final String? note;

  /// Stalled only: opens the lead's terminal.
  final VoidCallback? onTerminal;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: AtSpace.space6, bottom: AtSpace.space2),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(text, style: AtText.title.copyWith(fontWeight: FontWeight.w300, height: 1.3, color: AtColors.ink)),
            if (note case final note?) Padding(padding: const EdgeInsets.only(top: 4), child: Lbl(note)),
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
                  child: Glyph(GlyphShape.chevronDown, size: 16, color: AtColors.mu),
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
    if (receipt.past.isNotEmpty) (line: 'Nothing past a hard line without you', fact: 'you allowed ${receipt.past.join(' · ')}'),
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
