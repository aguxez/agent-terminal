/// The cards of the canvas's dock (goal #8283; Open Design
/// `explorations/beyond-chat/canvas.html`): one thing that waits at a time,
/// each answerable cold, and after an answer one line saying what happened and
/// what comes next. Nothing pulls you there: you go when ready.
library;

import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../design/glass.dart';
import '../../design/style.dart';
import '../../design/tokens.dart';
import '../../proto/messages.dart';
import '../../state/app_state.dart';
import '../../state/attention.dart';
import '../../state/canvas_model.dart';
import '../../state/derive.dart';
import '../agent_peek_of.dart';
import '../goal_calm.dart';
import '../menu_parts.dart' show BlurIn, MenuNote;
import '../question_block.dart';
import '../question_controls.dart';
import '../receiver_line.dart';
import 'dock_panel.dart';

/// What the dock holds.
sealed class DockView {
  const DockView();
}

/// One thing that waits, with where it stood among its kind when shown.
final class DockCard extends DockView {
  const DockCard(this.item, this.place);

  final Waiting item;
  final (int, int) place;
}

/// What happened, and what comes next other than [after].
final class DockOffer extends DockView {
  const DockOffer({this.said, this.after});

  final String? said;
  final String? after;
}

/// What the person does on a card.
sealed class DockAct {
  const DockAct();
}

final class AnswerAct extends DockAct {
  const AnswerAct(this.answer);

  final Answer answer;
}

final class WidenAct extends DockAct {
  const WidenAct();
}

final class ResumeAct extends DockAct {
  const ResumeAct();
}

/// Neither yes nor no: what to do instead.
final class SteerAct extends DockAct {
  const SteerAct(this.words);

  final String words;
}

final class LaterAct extends DockAct {
  const LaterAct();
}

/// Nudge, restart, park or mark reviewed.
final class DoToGoal extends DockAct {
  const DoToGoal(this.act);

  final GoalAct act;
}

/// A review's pull request or drafts; a prompt's terminal.
final class OpenAct extends DockAct {
  const OpenAct();
}

class AttentionDock extends StatelessWidget {
  const AttentionDock({
    required this.state,
    required this.attention,
    required this.view,
    required this.onAct,
    required this.onNext,
    required this.onDone,
    required this.onDismiss,
    super.key,
  });

  final AppState state;
  final Attention attention;

  /// Null while the dock is shut.
  final DockView? view;
  final void Function(Waiting item, DockAct act) onAct;
  final ValueChanged<Waiting> onNext;

  /// `Done for now`: the foot keeps one line of what is left.
  final VoidCallback onDone;

  /// A finger carried the dock away.
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) => DockPanel(
        label: switch (view) {
          DockCard(item: AskWaiting()) => 'Question',
          DockCard(item: StallWaiting()) => 'Stalled goal',
          DockCard(item: ReviewWaiting()) => 'Review',
          DockCard(item: MovedWaiting()) => 'What moved',
          DockOffer() || null => 'Dock',
        },
        onDismiss: onDismiss,
        child: view == null ? null : _DockBody(dock: this, view: view!),
      );
}

/// The card on top, which crosses over to the next in place: the panel stays,
/// its new words come out of a blur.
class _DockBody extends StatefulWidget {
  const _DockBody({required this.dock, required this.view});

  final AttentionDock dock;
  final DockView view;

  @override
  State<_DockBody> createState() => _DockBodyState();
}

class _DockBodyState extends State<_DockBody> {
  late final String _first = _keyOf(widget.view);
  bool _swapped = false;

  static String _keyOf(DockView view) => switch (view) {
        DockCard(:final item) => item.key,
        DockOffer(:final after, :final said) => 'offer $after $said',
      };

  @override
  Widget build(BuildContext context) {
    final key = _keyOf(widget.view);
    _swapped |= key != _first;
    final card = switch (widget.view) {
      DockCard(item: final AskWaiting item, :final place) =>
        _AskCard(dock: widget.dock, item: item, ask: item.ask, place: place),
      DockCard(item: final StallWaiting item, :final place) => _StallCard(dock: widget.dock, item: item, place: place),
      DockCard(item: final ReviewWaiting item, :final place) => _ReviewCard(dock: widget.dock, item: item, place: place),
      DockCard(item: final MovedWaiting item, :final place) => _MovedCard(dock: widget.dock, item: item, place: place),
      final DockOffer offer => _OfferCard(dock: widget.dock, offer: offer),
    };
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const DockGrab(),
        Flexible(
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(
              AtSpace.edgeSheet,
              0,
              AtSpace.edgeSheet,
              math.max(AtSpace.space4, MediaQuery.paddingOf(context).bottom),
            ),
            child: _CrossIn(key: ValueKey(key), play: _swapped, child: card),
          ),
        ),
      ],
    );
  }
}

/// New words in a panel already up: opacity out of a 2px blur. The first card
/// comes with the panel and plays nothing.
class _CrossIn extends StatelessWidget {
  const _CrossIn({required this.play, required this.child, super.key});

  final bool play;
  final Widget child;

  @override
  Widget build(BuildContext context) => play ? BlurIn(child: child) : child;
}

String _count((int, int) place) => place.$2 > 1 ? '${place.$1} of ${place.$2} · ' : '';

int _now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

Widget _gap([double height = AtSpace.space3]) => SizedBox(height: height);

List<Widget> _refusal(String goal, GoalAct act, String reason) => [
      MenuNote(actRefusal(goal, act), alert: true),
      _gap(AtSpace.space2),
      CodeTile(reason, selectable: false),
    ];

/// Two buttons side by side.
Widget _pair(AtButton one, AtButton? other) => other == null ? one : ButtonPair(first: one, second: other);

AtButton _ghost(String label, VoidCallback? onPressed, {bool small = false}) =>
    AtButton(label: label, look: ButtonLook.ghost, small: small, onPressed: onPressed);

/// What the question stands on: short names against their words.
class _Ground extends StatelessWidget {
  const _Ground(this.rows);

  final List<(String, String)> rows;

  @override
  Widget build(BuildContext context) => Container(
        decoration: BoxDecoration(
          color: AtGlassTokens.tonalWell(),
          borderRadius: BorderRadius.circular(AtGlassRadii.card),
          border: Border.all(color: AtGlassTokens.border()),
        ),
        padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3, vertical: AtSpace.space2),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final (name, words) in rows)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 1),
                child: MergeSemantics(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: MediaQuery.textScalerOf(context).scale(52),
                        child: Text(name, style: AtText.monoSmall.copyWith(color: AtColors.mu)),
                      ),
                      const SizedBox(width: AtSpace.space2),
                      Expanded(
                        child: Text(words, maxLines: 3, overflow: TextOverflow.ellipsis, style: AtText.monoSmall),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      );
}

class _AskCard extends StatefulWidget {
  const _AskCard({required this.dock, required this.item, required this.ask, required this.place});

  final AttentionDock dock;
  final Waiting item;
  final Ask ask;
  final (int, int) place;

  @override
  State<_AskCard> createState() => _AskCardState();
}

class _AskCardState extends State<_AskCard> {
  bool _steering = false;

  void _act(DockAct act) => widget.dock.onAct(widget.item, act);

  @override
  Widget build(BuildContext context) {
    final ask = widget.ask;
    final state = widget.dock.state;
    final pane = ask.pane;
    final task = ask.task ?? (pane == null ? null : askTaskOf(state, pane));
    final goalId = ask.goal;
    final goal = goalId == null ? null : _goal(state, ask.channel, goalId);
    final did = pane?.title.trim() ?? '';
    final ground = _Ground([
      if (goalId != null) ('goal', '#$goalId${goal == null ? '' : ' ${goal.$1}'}'),
      if (did.isNotEmpty) ('did', did) else if (task != null) ('did', 'worked on #${task.id}'),
      if (ask.kind is LineAsk) ('reach', 'past its terms · it asks before going on'),
    ]);
    final live = state.connection == Connection.live;
    if (_steering) {
      final lead = goal?.$2;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Lbl(askHeader(agent: ask.agent, task: task, place: widget.place.$1, waiting: widget.place.$2), maxLines: 3),
          _gap(),
          ground,
          _gap(),
          Text(_words(state, ask), maxLines: 4, overflow: TextOverflow.ellipsis, style: AtText.question),
          _gap(AtSpace.space4),
          ReceiverLine(AgentReceiver(
            ask.agent,
            told: lead == null || goalId == null || lead == ask.agent ? null : (lead: lead, goal: goalId),
          )),
          _gap(AtSpace.space2),
          ReplyField(live: true, autofocus: true, onSend: (words) => _act(SteerAct(words))),
        ],
      );
    }
    final kind = ask.kind;
    final line = kind is LineAsk ? kind : null;
    final held = line == null ? null : heldFor(line.goal);
    final prompt = kind is PromptAsk ? kind.question : null;
    // What only the terminal can answer, or what could not be read.
    final away = kind is PromptAsk && (prompt == null || prompt.kind is SecretQuestion || prompt.kind is UnreadableQuestion);
    return QuestionBlock(
      agent: ask.agent,
      task: task,
      place: widget.place.$1,
      waiting: widget.place.$2,
      framed: false,
      ground: ground,
      // Away from devbox an answer waits and goes when it is back.
      live: true,
      ask: switch (kind) {
        LineAsk(:final line) => HoldAsk(channelText(state, line.words)),
        HeldAsk(:final words) => OpenHoldAsk(
            channelMarkup(state, words),
            onResume: () => _act(const ResumeAct()),
            onReply: () => setState(() => _steering = true),
          ),
        PromptAsk(:final question) => PaneAsk(
            question ?? Question(pane: pane?.id ?? '', episode: 0, text: '', kind: const UnreadableQuestion([])),
          ),
      },
      onAnswer: (answer) => _act(AnswerAct(answer)),
      trailing: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (held != null) ...[
            Lbl(held),
            Text('The other tasks are done.', style: AtText.small.copyWith(color: AtColors.mu)),
          ],
          if (line != null) ...[
            WidenFold(
              key: ValueKey('widen ${ask.key}'),
              goal: line.goal.id,
              kind: line.line.kind,
              onWiden: () => _act(const WidenAct()),
            ),
            _gap(AtSpace.space2),
          ],
          _pair(
            line != null
                ? _ghost('Steer', () => setState(() => _steering = true), small: true)
                : away
                    ? AtButton(
                        label: prompt?.kind is SecretQuestion ? 'Type it' : 'Open terminal',
                        look: prompt?.kind is SecretQuestion ? ButtonLook.primary : ButtonLook.ghost,
                        small: true,
                        onPressed: live && pane != null ? () => _act(const OpenAct()) : null,
                      )
                    : _ghost('Later', () => _act(const LaterAct()), small: true),
            line != null || away ? _ghost('Later', () => _act(const LaterAct()), small: true) : null,
          ),
        ],
      ),
    );
  }
}

/// A goal's title and its lead's name, as the workspace's log or the fleet has
/// them.
(String, String?)? _goal(AppState state, String? channel, String id) {
  if (channel == null) return null;
  final logged = goalIn(state, channel, id);
  final told = state.workspaces
      .map((workspace) => workspace.channel)
      .where((summary) => summary?.id == channel)
      .firstOrNull
      ?.goals
      .where((goal) => goal.id == id)
      .firstOrNull;
  if (logged == null && told == null) return null;
  final title = logged == null ? channelText(state, told!.title) : titleAndDetail(channelText(state, logged.text)).$1;
  final lead = told?.lead ?? logged?.lead;
  return (title, lead == null ? null : authorName(state, lead));
}

String _words(AppState state, Ask ask) => switch (ask.kind) {
      LineAsk(:final line) => channelText(state, line.words),
      HeldAsk(:final words) => titleAndDetail(channelText(state, words)).$1,
      PromptAsk(:final question) => question?.text ?? "Its question couldn't be read.",
    };

class _StallCard extends StatelessWidget {
  const _StallCard({required this.dock, required this.item, required this.place});

  final AttentionDock dock;
  final StallWaiting item;
  final (int, int) place;

  @override
  Widget build(BuildContext context) {
    final goal = item.goal;
    final row = goal.source.row;
    final quiet = item.quietSince;
    final lead = goal.leadName ?? 'Its lead';
    final working = goal.tasks.where((task) => task.state == CanvasTaskState.working).firstOrNull;
    final doing = goal.lead?.title.trim() ?? '';
    final at = working != null
        ? ['#${working.id} ${working.title}', ?working.holder].join(' · ')
        : doing.isNotEmpty
            ? doing
            : 'nothing since it started';
    void act(DockAct act) => dock.onAct(item, act);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        HeadCut(
          head: '${_count(place)}#${goal.id} ${goal.title}',
          tail: TextSpan(text: ' stalled${quiet == null ? '' : ' · quiet ${ago(_now() - quiet)}'}'),
          maxLines: 3,
          style: AtText.label.copyWith(color: AtColors.mu),
        ),
        _gap(),
        _Ground([
          ('goal', '#${goal.id} ${goal.title}'),
          ('at', at),
          ('left', row.tasks == 0 ? 'nothing lost' : '${row.tasks - row.done} of ${row.tasks} tasks open · nothing lost'),
        ]),
        _gap(),
        Text('$lead stopped without finishing or asking.', style: AtText.question),
        if (goal.refused case final refused?) ..._refusal(goal.id, refused.act, refused.reason),
        _gap(AtSpace.space4),
        _pair(
          _ghost('Park', () => act(const DoToGoal(GoalAct.park))),
          AtButton(label: 'Nudge', onPressed: () => act(const DoToGoal(GoalAct.nudge))),
        ),
        _gap(AtSpace.space2),
        _pair(
          _ghost('Restart', () => act(const DoToGoal(GoalAct.restart)), small: true),
          _ghost('Later', () => act(const LaterAct()), small: true),
        ),
      ],
    );
  }
}

class _ReviewCard extends StatelessWidget {
  const _ReviewCard({required this.dock, required this.item, required this.place});

  final AttentionDock dock;
  final ReviewWaiting item;
  final (int, int) place;

  @override
  Widget build(BuildContext context) {
    final standing = item.standing;
    final read = standing.waits == Waits.read;
    final finished = standing.finishedAt;
    final pr = standing.pr;
    final result = titleAndDetail(channelText(dock.state, standing.result ?? '')).$1;
    final came = result.isNotEmpty ? result : pr == null ? '' : 'PR #${pr.number}';
    final named = pr == null ? 'The PR' : 'PR #${pr.number}';
    void act(DockAct act) => dock.onAct(item, act);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Lbl(
          '${_count(place)}${read ? 'ready to read' : 'ready for your review'}'
          '${finished == null ? '' : ' · finished ${ago(_now() - finished)} ago'}',
          maxLines: 2,
        ),
        _gap(),
        _Ground([
          ('goal', '#${standing.id} ${item.title}'),
          if (came.isNotEmpty) ('came', came),
          ('owes', read ? 'your read, before anything goes out' : 'your review; nothing merges without you'),
        ]),
        _gap(),
        Text(
          read ? 'The drafts are done and wait on your read.' : 'The work is done. $named waits on your review.',
          style: AtText.question,
        ),
        if (item.refused case final reason?) ..._refusal(standing.id, GoalAct.reviewed, reason),
        _gap(AtSpace.space4),
        _pair(
          _ghost('Later', () => act(const LaterAct())),
          AtButton(label: read ? 'Mark read' : 'Mark reviewed', onPressed: () => act(const DoToGoal(GoalAct.reviewed))),
        ),
        if (read || pr != null) ...[
          _gap(AtSpace.space2),
          _ghost(read ? 'Open the drafts' : 'Open PR #${pr!.number}', () => act(const OpenAct()), small: true),
        ],
      ],
    );
  }
}

class _MovedCard extends StatelessWidget {
  const _MovedCard({required this.dock, required this.item, required this.place});

  final AttentionDock dock;
  final MovedWaiting item;
  final (int, int) place;

  @override
  Widget build(BuildContext context) {
    final goal = item.goal;
    final doing = goal.lead?.title.trim() ?? '';
    return _Following(
      key: ValueKey(item.key),
      attention: dock.attention,
      after: item.key,
      builder: (next) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Lbl('${_count(place)}moved · ${ago(_now() - item.movedAt)} ago'),
          _gap(),
          _Ground([
            ('goal', '#${goal.id} ${goal.title}'),
            ('since', item.news),
            ('now', doing.isNotEmpty ? doing : goal.line),
          ]),
          _gap(AtSpace.space4),
          if (next == null)
            AtButton(label: 'Done', onPressed: dock.onDone)
          else
            _pair(_ghost('Done for now', dock.onDone), AtButton(label: 'Next', onPressed: () => dock.onNext(next))),
        ],
      ),
    );
  }
}

/// What comes after the card on show, fixed as the card opens: a second button
/// turning up later would take half of Done from under the thumb, and another
/// item taking the preview's place would send Next somewhere unread.
class _Following extends StatefulWidget {
  const _Following({required this.attention, required this.after, required this.builder, super.key});

  final Attention attention;
  final String? after;
  final Widget Function(Waiting? next) builder;

  @override
  State<_Following> createState() => _FollowingState();
}

class _FollowingState extends State<_Following> {
  late final String? _first = widget.attention.next(after: widget.after)?.key;

  @override
  Widget build(BuildContext context) {
    final first = _first;
    // The one named goes only when it stops waiting; the queue's head stands in.
    final next = first == null ? null : widget.attention.byKey(first) ?? widget.attention.next(after: widget.after);
    return widget.builder(next);
  }
}

class _OfferCard extends StatelessWidget {
  const _OfferCard({required this.dock, required this.offer});

  final AttentionDock dock;
  final DockOffer offer;

  (String, String) _next(Waiting next) => switch (next) {
        AskWaiting(:final ask) => (
            ask.goal == null ? 'next · ${ask.agent} asks' : 'next · ${ask.agent} asks in #${ask.goal}',
            _words(dock.state, ask),
          ),
        StallWaiting(:final goal, :final quietSince) => (
            'next · #${goal.id} stalled${quietSince == null ? '' : ' · quiet ${ago(_now() - quietSince)}'}',
            goal.title,
          ),
        ReviewWaiting(:final standing, :final title) => (
            'next · #${standing.id} · ${standing.waits == Waits.read ? 'ready to read' : 'ready for your review'}',
            title,
          ),
        MovedWaiting(:final goal) => (
            'next · what moved · ${dock.attention.moved.length} goal${dock.attention.moved.length == 1 ? '' : 's'}',
            '#${goal.id} ${goal.title}',
          ),
      };

  @override
  Widget build(BuildContext context) {
    final said = offer.said;
    return _Following(
      key: ValueKey('offer ${offer.after}'),
      attention: dock.attention,
      after: offer.after,
      builder: (next) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (said != null) ...[
            Semantics(liveRegion: true, child: Lbl(said, color: AtColors.ink, maxLines: 3)),
            _gap(),
          ],
          if (next != null) ...[
            Lbl(_next(next).$1, maxLines: 2),
            _gap(AtSpace.space1),
            Text(_next(next).$2, maxLines: 2, overflow: TextOverflow.ellipsis, style: AtText.ui),
            _gap(AtSpace.space4),
            _pair(_ghost('Done for now', dock.onDone), AtButton(label: 'Next', onPressed: () => dock.onNext(next))),
          ] else
            AtButton(label: 'Done', onPressed: dock.onDone),
        ],
      ),
    );
  }
}
