/// The agent peek (decision CJ): one sheet from any tile. Who it is, the goal
/// it works on, its question or what it is doing, Open terminal and Hold to
/// terminate.
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../design/glass.dart';
import '../design/pane.dart';
import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../design/focus_ring.dart';
import 'hold_to_confirm.dart';
import 'menu_parts.dart';
import 'question_block.dart';
import 'strip_tile.dart';

/// The goal an agent leads or works on; [task] is the one it works on.
final class PeekGoal {
  const PeekGoal({required this.id, required this.title, this.task});

  /// The goal's number, without `#`.
  final String id;
  final String title;
  final AskTask? task;
}

/// The question an agent waits on.
final class PeekQuestion {
  const PeekQuestion(this.ask, {this.task});

  final BlockAsk ask;
  final AskTask? task;

  bool get secret => switch (ask) {
        PaneAsk(question: Question(kind: SecretQuestion())) => true,
        _ => false,
      };
}

final class PeekAgent {
  const PeekAgent({
    required this.tile,
    required this.workspace,
    required this.tab,
    this.goal,
    this.question,
    this.doing = '',
    this.lastSeen,
  });

  final TileAgent tile;
  final String workspace;
  final int tab;
  final PeekGoal? goal;
  final PeekQuestion? question;

  /// What it is doing or last said, shown when it asks nothing.
  final String doing;

  /// Its status at the last snapshot, while devbox is away: nothing here can
  /// be answered, opened or terminated until it is back (decision AN).
  final AgentStatus? lastSeen;

  bool get stale => tile.status == null;
}

/// Opens [builder]'s peek as a sheet, or in the docked pane on a wide window.
/// It is dragged by its grab bar alone, so holding and scrolling stay its own.
Future<void> showAgentPeek({required BuildContext context, required WidgetBuilder builder}) => atSheet<void>(
      context: context,
      backgroundColor: const Color(0x00000000),
      barrierColor: AtColors.scrim,
      isScrollControlled: true,
      enableDrag: false,
      sheetAnimationStyle: sheetMotion(context),
      builder: builder,
    );

class AgentPeek extends StatelessWidget {
  const AgentPeek({
    required this.agent,
    required this.onOpenGoal,
    required this.onOpenTerminal,
    required this.onTerminate,
    required this.onAnswer,
    this.onResume,
    this.replies = const [],
    this.answering = false,
    this.terminating = false,
    this.refused,
    super.key,
  });

  final PeekAgent agent;
  final VoidCallback onOpenGoal;
  final VoidCallback onOpenTerminal;
  final VoidCallback onTerminate;
  final ValueChanged<Answer> onAnswer;

  /// Resume on a hold of a task of no goal, whose reply comes by [onAnswer].
  final VoidCallback? onResume;

  /// Your replies into that task the board does not show yet.
  final List<Widget> replies;

  /// An answer is on its way: the question stays, its buttons wait.
  final bool answering;

  /// herdr is at it: the hold waits.
  final bool terminating;

  /// Why the host would not terminate it, in its own words.
  final String? refused;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    // The sheet rides on the keyboard, and stops short of the screen's top.
    final room = media.size.height - media.viewInsets.bottom - media.viewPadding.top - AtSizes.hit;
    final docked = AtPaneScope.of(context);
    final body = Flexible(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          AtSpace.edgeSheet,
          AtSpace.space2,
          AtSpace.edgeSheet,
          AtSpace.space5 + (docked ? media.padding.bottom : 0),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: _parts(),
        ),
      ),
    );
    if (docked) return Column(children: [const SizedBox(height: AtSpace.space3), body]);
    return Padding(
      padding: EdgeInsets.fromLTRB(12, 0, 12, media.viewInsets.bottom + 12 + media.padding.bottom),
      child: _GrabSheet(room: room, child: body),
    );
  }

  List<Widget> _parts() {
    final tile = agent.tile;
    final question = agent.question;
    final live = !agent.stale;
    final secret = live && (question?.secret ?? false);
    return [
      _Head(agent),
      if (agent.goal case final goal?) ...[
        const SizedBox(height: AtSpace.space4),
        _GoalRow(goal: goal, leads: tile.leads != null, onTap: onOpenGoal),
      ],
      const SizedBox(height: AtSpace.space4),
      if (question != null)
        QuestionBlock(
          agent: tile.name,
          ask: question.ask,
          task: question.task,
          onAnswer: onAnswer,
          onResume: onResume,
          live: live && !answering,
          surface: AtGlassTokens.tonalWell(),
        )
      else if (agent.doing.isNotEmpty)
        Text(agent.doing, style: AtText.body),
      for (final reply in replies) ...[const SizedBox(height: AtSpace.space2), reply],
      if (question != null || replies.isNotEmpty || agent.doing.isNotEmpty) const SizedBox(height: AtSpace.space4),
      // Decision Y: a secret is typed in the terminal, so opening it answers.
      AtButton(
        label: secret ? 'Type it' : 'Open terminal',
        look: secret ? ButtonLook.primary : ButtonLook.ghost,
        onPressed: live ? onOpenTerminal : null,
      ),
      const SizedBox(height: AtSpace.space2),
      if (tile.leads != null)
        const Lbl('// a lead ends when its goal closes', maxLines: 2)
      else
        HoldToConfirm.terminate(onTerminate: live && !terminating ? onTerminate : null),
      if (refused case final reason?) ...[
        MenuNote("// ${tile.name} wasn't terminated", alert: true),
        const SizedBox(height: AtSpace.space2),
        CodeTile(reason),
      ],
    ];
  }
}

class _Head extends StatelessWidget {
  const _Head(this.agent);

  final PeekAgent agent;

  @override
  Widget build(BuildContext context) {
    final status = agent.tile.status;
    final word = status?.word ?? 'last seen${agent.lastSeen == null ? '' : ' · ${agent.lastSeen!.word}'}';
    return Row(
      children: [
        ExcludeSemantics(child: AgentSquare(agent.tile)),
        const SizedBox(width: AtSpace.space3),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Semantics(header: true, child: Text(agent.tile.name, style: AtText.display)),
              const SizedBox(height: AtSpace.space1),
              Row(
                children: [
                  StatusDot(
                    blocked: status == AgentStatus.blocked,
                    hollow: agent.stale,
                    hollowColor: AtColors.mu,
                    color: switch (status) {
                      AgentStatus.working => AtColors.stWorking,
                      AgentStatus.done => AtColors.stDone,
                      _ => AtColors.stIdle,
                    },
                  ),
                  const SizedBox(width: AtSpace.space2),
                  Flexible(child: Lbl('$word · ${agent.workspace} › tab ${agent.tab}', maxLines: 2)),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// The goal as a row that goes there.
class _GoalRow extends StatelessWidget {
  const _GoalRow({required this.goal, required this.leads, required this.onTap});

  final PeekGoal goal;
  final bool leads;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final how = leads
        ? 'leads this goal'
        : switch (goal.task) {
            final task? => 'works on #${task.id} · ${task.title}',
            null => null,
          };
    return Semantics(
      container: true,
      button: true,
      label: ['#${goal.id} ${goal.title}', ?how].join(', '),
      onTap: onTap,
      excludeSemantics: true,
      child: FocusRing(
        onActivate: onTap,
        child: Pressable(
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 60),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: AtSpace.space2),
            decoration: BoxDecoration(
              color: AtGlassTokens.tonalWell(),
              borderRadius: BorderRadius.circular(AtGlassRadii.control),
              border: Border.all(color: AtGlassTokens.border()),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text('#${goal.id} ${goal.title}', style: AtText.ui),
                      if (how != null) ...[const SizedBox(height: AtSpace.spaceHalf), Lbl(how, maxLines: 2)],
                    ],
                  ),
                ),
                const SizedBox(width: AtSpace.space3),
                Text('›', style: AtText.ui),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The sheet's paper and its grab bar. The sheet follows the finger on the
/// bar, with friction upwards, and goes on a flick or past a quarter of its
/// height; let go sooner it comes back.
class _GrabSheet extends StatefulWidget {
  const _GrabSheet({required this.room, required this.child});

  final double room;
  final Widget child;

  @override
  State<_GrabSheet> createState() => _GrabSheetState();
}

class _GrabSheetState extends State<_GrabSheet> with SingleTickerProviderStateMixin {
  static const _flick = 500.0;

  late final _offset = AnimationController.unbounded(vsync: this);
  double _pulled = 0;
  bool _armed = false;

  /// Pulled far enough down that letting go dismisses.
  bool _past() => _offset.value > (context.size?.height ?? widget.room) / 4;

  @override
  void dispose() {
    _offset.dispose();
    super.dispose();
  }

  void _start(DragStartDetails _) {
    _offset.stop();
    _pulled = _offset.value < 0 ? _offset.value * 6 : _offset.value;
    _armed = _past();
  }

  void _update(DragUpdateDetails details) {
    _pulled += details.delta.dy;
    _offset.value = _pulled > 0 ? _pulled : _pulled / 6;
    final armed = _past();
    if (armed && !_armed) unawaited(HapticFeedback.selectionClick());
    _armed = armed;
  }

  void _end(DragEndDetails details) {
    if (_past() || details.velocity.pixelsPerSecond.dy > _flick) {
      // The route slides out from wherever the finger left the sheet.
      unawaited(Navigator.of(context).maybePop());
    } else {
      _back();
    }
  }

  void _back() {
    if (MediaQuery.disableAnimationsOf(context)) {
      _offset.value = 0;
    } else {
      unawaited(_offset.animateTo(0, duration: AtMotion.tEnter, curve: AtMotion.easeOut));
    }
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: _offset,
        builder: (_, child) => Transform.translate(offset: Offset(0, _offset.value), child: child),
        child: Container(
          key: const ValueKey('agent peek'),
          constraints: BoxConstraints(maxHeight: widget.room),
          decoration: BoxDecoration(
            color: AtGlassTokens.tonalSurface(),
            borderRadius: BorderRadius.circular(AtGlassRadii.sheet),
            border: Border.all(color: AtGlassTokens.border()),
            boxShadow: AtGlassTokens.ambientShadow(elevated: true),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(AtGlassRadii.sheet),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                GestureDetector(
                  key: const ValueKey('grab bar'),
                  behavior: HitTestBehavior.opaque,
                  onVerticalDragStart: _start,
                  onVerticalDragUpdate: _update,
                  onVerticalDragEnd: _end,
                  onVerticalDragCancel: _back,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 10, AtSpace.edgeSheet, 6),
                    child: Center(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: AtColors.line,
                          borderRadius: BorderRadius.circular(AtGlassRadii.pill),
                        ),
                        child: const SizedBox(width: 36, height: 4),
                      ),
                    ),
                  ),
                ),
                widget.child,
              ],
            ),
          ),
        ),
      );
}
