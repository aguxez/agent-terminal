/// The one queue the head's count walks in the dock (goal #8283; Open Design
/// `specs/canvas-handoff.md`): questions, goals that went quiet, finished work
/// that waits on your review, then what moved. What you put off comes after all
/// of those. Pure: read from the canvas's model and what the phone remembers.
library;

import 'dart:math' as math;

import '../proto/messages.dart';
import 'app_state.dart';
import 'canvas_acts.dart';
import 'attention_memory.dart';
import 'canvas_model.dart';
import 'derive.dart';

export 'attention_memory.dart';

sealed class Waiting {
  const Waiting();

  /// Tells one card from another, and a thing from itself once it has changed:
  /// what was put off comes back to the front when it does.
  String get key;
}

final class AskWaiting extends Waiting {
  const AskWaiting(this.ask);

  final Ask ask;

  @override
  String get key => ask.key;
}

final class StallWaiting extends Waiting {
  const StallWaiting(this.goal);

  final CanvasGoal goal;

  /// When it last moved, Unix seconds; null where the host has not said.
  int? get quietSince => goal.standing?.movedAt;

  @override
  String get key => 'stall ${goal.id} ${quietSince ?? ''}';
}

final class ReviewWaiting extends Waiting {
  const ReviewWaiting(this.standing, this.title, {this.refused});

  final GoalStanding standing;
  final String title;

  /// Why the host did not take your mark.
  final String? refused;

  @override
  String get key => 'review ${standing.id}';
}

final class MovedWaiting extends Waiting {
  const MovedWaiting(this.goal, this.movedAt, this.news);

  final CanvasGoal goal;
  final int movedAt;

  /// `#9 done · #10 started`.
  final String news;

  @override
  String get key => 'moved ${goal.id}';
}

/// The queue as it stands. Each list is in walking order, what was put off at
/// its end.
final class Attention {
  const Attention({
    required this.asks,
    required this.stalls,
    required this.reviews,
    required this.moved,
    required this.memory,
  });

  final List<AskWaiting> asks;
  final List<StallWaiting> stalls;
  final List<ReviewWaiting> reviews;
  final List<MovedWaiting> moved;
  final AttentionMemory memory;

  /// What waits on you; what only moved is news.
  int get waiting => asks.length + stalls.length + reviews.length;

  bool get isEmpty => waiting == 0 && moved.isEmpty;

  bool _fresh(Waiting item) => memory.turnOf(item.key) == null;

  /// Everything in the order it is walked.
  Iterable<Waiting> get walk sync* {
    yield* asks.where(_fresh);
    yield* stalls.where(_fresh);
    yield* reviews.where(_fresh);
    yield* moved;
    yield* asks.where((item) => !_fresh(item));
    yield* stalls.where((item) => !_fresh(item));
    yield* reviews.where((item) => !_fresh(item));
  }

  /// What comes next, other than the card [after].
  Waiting? next({String? after}) => walk.where((item) => item.key != after).firstOrNull;

  Waiting? byKey(String key) => walk.where((item) => item.key == key).firstOrNull;

  /// Where [item] stands among its own kind, from 1, and how many there are.
  (int, int) place(Waiting item) {
    final List<Waiting> kind = switch (item) {
      AskWaiting() => asks,
      StallWaiting() => stalls,
      ReviewWaiting() => reviews,
      MovedWaiting() => moved,
    };
    return (kind.indexWhere((each) => each.key == item.key) + 1, kind.length);
  }
}

/// [since] is when you last had a goal open, Unix seconds; null counts nothing
/// in it as new (decision BK).
Attention attentionOf(
  AppState state,
  String? channel,
  CanvasModel model,
  AttentionMemory memory, {
  required int? Function(String goal) since,
}) {
  List<T> later<T extends Waiting>(List<T> items) {
    final fresh = [for (final item in items) if (memory.turnOf(item.key) == null) item];
    final put = [for (final item in items) if (memory.turnOf(item.key) != null) item]
      ..sort((a, b) => memory.turnOf(a.key)!.compareTo(memory.turnOf(b.key)!));
    return [...fresh, ...put];
  }

  int byQuiet(int? a, int? b) => (a ?? 0).compareTo(b ?? 0);

  final stalls = [
    for (final goal in model.goals)
      if (goal.state == CanvasGoalState.stalled && goal.sending.isEmpty) StallWaiting(goal),
  ]..sort((a, b) => byQuiet(a.quietSince, b.quietSince));

  final reviewing = [
    for (final act in state.mutations.of<GoalActing>())
      if (act.channel == channel && act.act == GoalAct.reviewed) act,
  ];
  final marked = {for (final act in reviewing) if (act.unsent) act.goal};
  final refused = {for (final act in reviewing) act.goal: ?act.failure};
  final reviews = [
    for (final standing in state.canvases[channel]?.goals ?? const <GoalStanding>[])
      if (standing.waits != null && standing.parked == null && !marked.contains(standing.id))
        ReviewWaiting(standing, channelText(state, standing.title), refused: refused[standing.id]),
  ]..sort((a, b) => byQuiet(a.standing.finishedAt, b.standing.finishedAt));

  final moved = <MovedWaiting>[];
  for (final goal in model.goals) {
    final standing = goal.standing;
    if (standing == null || goal.state != CanvasGoalState.working || goal.sending.isNotEmpty) continue;
    final last = since(goal.id);
    final been = memory.seen[goal.id];
    if (last == null && been == null) continue;
    final from = math.max(last ?? 0, been ?? 0);
    if (standing.movedAt <= from) continue;
    moved.add(MovedWaiting(goal, standing.movedAt, newsSince(standing, from)));
  }
  moved.sort((a, b) => a.movedAt.compareTo(b.movedAt));

  return Attention(
    asks: later([for (final ask in model.asks) AskWaiting(ask)]),
    stalls: later(stalls),
    reviews: later(reviews),
    moved: moved,
    memory: memory,
  );
}

/// The most moves one line names, newest kept.
const _newsMost = 4;

/// `#9 done · 2 questions`; `it moved` for a goal only a reply moved.
String newsSince(GoalStanding standing, int since) {
  final moves = standing.moves.where((move) => move.at > since).toList();
  final asked = moves.where((move) => move.what == Moved.asked).length;
  final said = <String>[
    for (final move in moves)
      if (move.what != Moved.asked)
        switch (move.task) {
          _ when move.what == Moved.finished => 'finished',
          final task? => '#$task ${move.what.json}',
          null => move.what.json,
        },
    if (asked > 0) _many(asked, 'question'),
  ];
  if (said.isEmpty) return 'it moved';
  return said.sublist(math.max(0, said.length - _newsMost)).join(' · ');
}

/// `35 min`, `2 h 10`, `2 d 4 h`.
String ago(int seconds) {
  final minutes = math.max(0, seconds ~/ 60);
  if (minutes < 60) return '$minutes min';
  if (minutes < 1440) {
    return '${minutes ~/ 60} h${minutes % 60 == 0 ? '' : ' ${minutes % 60}'}';
  }
  final hours = (minutes % 1440) ~/ 60;
  return '${minutes ~/ 1440} d${hours == 0 ? '' : ' $hours h'}';
}

String _many(int count, String one, [String? more]) => '$count ${count == 1 ? one : more ?? '${one}s'}';

/// What the head's count says to a screen reader: `1 question, 2 stalled,
/// 3 moved`.
String attentionSaid(Attention attention) => [
      if (attention.asks.isNotEmpty) _many(attention.asks.length, 'question'),
      if (attention.stalls.isNotEmpty) '${attention.stalls.length} stalled',
      if (attention.reviews.isNotEmpty) '${attention.reviews.length} to review',
      if (attention.moved.isNotEmpty) '${attention.moved.length} moved',
    ].join(', ');

/// The line left in the foot once you are done: `nothing needs you · 6 working
/// · 15 loose · 2 in tray`.
String leftLine(AppState state, String? channel, CanvasModel model, Attention attention) {
  final notes = state.canvases[channel]?.notes ?? const <CanvasNote>[];
  final tray = notes.where((note) => note.brought?.waiting ?? false).length;
  final loose = notes.where((note) => note.goal == null && !(note.brought?.waiting ?? false)).length;
  final working = model.goals.where((goal) => goal.state == CanvasGoalState.working).length;
  final held = state.mutations.of<Held>().length +
      state.mutations.of<GoalActing>().where((act) => act.unsent).length;
  final asks = attention.asks.length;
  final stalls = attention.stalls.length;
  final reviews = attention.reviews.length;
  return [
    if (asks > 0) '${_many(asks, 'question')} wait${asks == 1 ? 's' : ''}',
    if (stalls > 0) '$stalls stalled',
    if (reviews > 0) '$reviews to review',
    if (attention.waiting == 0) 'nothing needs you',
    '$working working',
    if (loose > 0) '$loose loose',
    if (tray > 0) '$tray in tray',
    if (held > 0) '$held to send',
  ].join(' · ');
}
