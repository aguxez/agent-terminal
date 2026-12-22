/// The question block (decision CK): one component wherever a question is
/// answered, the goal's dock, the agent peek and the terminal. Who asks about
/// which task, the question, what it is about, and its answers.
library;

import 'dart:async';

import 'package:flutter/widgets.dart';

import '../design/glass.dart';
import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import 'markdown_view.dart';
import 'menu_parts.dart' show BlurIn;
import 'question_controls.dart';

/// What is being asked.
sealed class BlockAsk {
  const BlockAsk();
}

/// An agent's own prompt, of any kind its adapter reads.
final class PaneAsk extends BlockAsk {
  const PaneAsk(this.question);

  final Question question;
}

/// A task held on the board until you allow or deny it. [more] are other ways
/// to allow, answered with a [PickAnswer] into the list (decision AM).
final class HoldAsk extends BlockAsk {
  const HoldAsk(this.text, {this.code, this.more = const []});

  final String text;

  /// The command or file it is about.
  final String? code;
  final List<String> more;
}

/// A board hold that is no hard line: it takes a resume or a reply, so it
/// has no allow or deny.
final class OpenHoldAsk extends BlockAsk {
  const OpenHoldAsk(this.text, {required this.onResume, required this.onReply});

  final String text;
  final VoidCallback? onResume;
  final VoidCallback onReply;
}

/// A task of no goal held for you, answered where its agent is looked at: the
/// block takes the words itself, as no goal's box is there to.
final class LooseHoldAsk extends BlockAsk {
  const LooseHoldAsk(this.text);

  final String text;
}

/// The task a question is about.
typedef AskTask = ({String id, String title});

/// `1 of 2 · codex-2 asks · #6 Run the migration on staging`. The count is
/// there only while more than one waits in the goal.
String askHeader({required String agent, AskTask? task, int waiting = 1, int place = 1}) => [
      if (waiting > 1) '$place of $waiting',
      '$agent asks',
      if (task != null) '#${task.id} ${task.title}',
    ].join(' · ');

class QuestionBlock extends StatelessWidget {
  const QuestionBlock({
    required this.agent,
    required this.ask,
    required this.onAnswer,
    this.task,
    this.waiting = 1,
    this.place = 1,
    this.live = true,
    this.typeSecret = false,
    this.surface,
    this.trailing,
    this.onResume,
    this.ground,
    this.framed = true,
    this.arrivalKey,
    super.key,
  });

  /// Which question this is, where another can take its place while the block
  /// stays up (decision 96): the goal's dock and zen's foot. Null where none does.
  final Object? arrivalKey;

  final String agent;
  final BlockAsk ask;
  final ValueChanged<Answer> onAnswer;
  final AskTask? task;

  /// How many questions wait in the goal; this one is shown first of them (decision CK).
  final int waiting;

  /// Which of [waiting] this one is, where a queue walks past the first.
  final int place;

  /// What makes the question answerable cold, between its header and it.
  final Widget? ground;

  /// False where what holds the block is its edge already: the canvas's dock.
  final bool framed;

  /// False while devbox is away or an answer is on its way.
  final bool live;

  /// True only in the terminal, where a secret is typed (decision Y).
  final bool typeSecret;

  /// The block's ground: paper when null, the tile surface inside a sheet.
  final Color? surface;

  /// What leads to an answer the block cannot give, under the question.
  final Widget? trailing;

  /// Resume on a [LooseHoldAsk].
  final VoidCallback? onResume;

  Widget _controls(Question question) => QuestionControls(
        // The next question in the queue starts with an empty reply.
        key: ValueKey((task?.id, question.pane, question.episode, question.text)),
        question: question,
        agent: agent,
        onAnswer: onAnswer,
        padding: EdgeInsets.zero,
        typeSecret: typeSecret,
        live: live,
        framed: false,
      );

  Widget _openHold(OpenHoldAsk hold) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InlineText(style: AtText.question, runs: linkRuns(hold.text)),
          const SizedBox(height: AtSpace.space3),
          _HoldButtons(onResume: live ? hold.onResume : null, onReply: hold.onReply),
        ],
      );

  @override
  Widget build(BuildContext context) {
    final header = askHeader(agent: agent, task: task, waiting: waiting, place: place);
    return Semantics(
      container: true,
      label: header,
      explicitChildNodes: true,
      child: Container(
        padding: framed ? const EdgeInsets.all(AtSpace.space4) : EdgeInsets.zero,
        decoration: framed
            ? BoxDecoration(
                color: surface ?? AtColors.paper,
                borderRadius: BorderRadius.circular(AtGlassRadii.card),
                border: Border.all(color: AtGlassTokens.border()),
              )
            : null,
        child: _Arrival(
          arrivalKey: arrivalKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ExcludeSemantics(child: Lbl(header, maxLines: 3)),
              const SizedBox(height: AtSpace.space3),
              if (ground case final ground?) ...[ground, const SizedBox(height: AtSpace.space3)],
              Flexible(
                child: switch (ask) {
                  PaneAsk(:final question) => _controls(question),
                  HoldAsk(:final text, :final code, :final more) =>
                    _controls(Question(pane: '', episode: 0, text: text, kind: ApproveQuestion(code, more: more))),
                  final OpenHoldAsk hold => _openHold(hold),
                  LooseHoldAsk(:final text) => _LooseHold(
                      key: ValueKey(task?.id),
                      text: text,
                      live: live,
                      onResume: onResume,
                      onReply: (words) => onAnswer(ReplyAnswer(words)),
                    ),
                },
              ),
              if (trailing case final trailing?) ...[const SizedBox(height: AtSpace.space3), trailing],
            ],
          ),
        ),
      ),
    );
  }
}

/// A block's contents where one question takes another's place: the frame
/// stays and the new ones come out of a blur. They take no tap for a moment, so
/// a second tap meant for the old cannot answer them. The first are simply there.
class _Arrival extends StatefulWidget {
  const _Arrival({required this.arrivalKey, required this.child});

  final Object? arrivalKey;
  final Widget child;

  @override
  State<_Arrival> createState() => _ArrivalState();
}

class _ArrivalState extends State<_Arrival> {
  bool _swapped = false;
  Timer? _deaf;

  @override
  void didUpdateWidget(_Arrival old) {
    super.didUpdateWidget(old);
    if (old.arrivalKey == widget.arrivalKey) return;
    _swapped = true;
    _deaf?.cancel();
    _deaf = Timer(AtMotion.tEnter, () => setState(() => _deaf = null));
  }

  @override
  void dispose() {
    _deaf?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ExcludeFocus(excluding: _deaf != null, child: IgnorePointer(
        ignoring: _deaf != null,
        child: KeyedSubtree(
          key: ValueKey(widget.arrivalKey),
          child: _swapped ? BlurIn(child: widget.child) : widget.child,
        ),
      ));
}

class _HoldButtons extends StatelessWidget {
  const _HoldButtons({required this.onResume, required this.onReply});

  final VoidCallback? onResume;
  final VoidCallback onReply;

  @override
  Widget build(BuildContext context) => Row(
        children: [
          Expanded(child: AtButton(label: 'Resume', look: ButtonLook.ghost, onPressed: onResume)),
          const SizedBox(width: AtSpace.space2),
          Expanded(child: AtButton(label: 'Reply', onPressed: onReply)),
        ],
      );
}

/// Resume and Reply; Reply opens the block's own field for the words.
class _LooseHold extends StatefulWidget {
  const _LooseHold({required this.text, required this.live, required this.onResume, required this.onReply, super.key});

  final String text;
  final bool live;
  final VoidCallback? onResume;
  final ValueChanged<String> onReply;

  @override
  State<_LooseHold> createState() => _LooseHoldState();
}

class _LooseHoldState extends State<_LooseHold> {
  bool _replying = false;

  @override
  Widget build(BuildContext context) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InlineText(style: AtText.question, runs: linkRuns(widget.text)),
          const SizedBox(height: AtSpace.space3),
          if (_replying)
            ReplyField(live: widget.live, autofocus: true, onSend: widget.onReply)
          else
            _HoldButtons(
              onResume: widget.live ? widget.onResume : null,
              onReply: () => setState(() => _replying = true),
            ),
        ],
      );
}
