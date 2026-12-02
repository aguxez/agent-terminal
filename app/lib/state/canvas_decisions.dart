/// What the person decides from the canvas (goal #8283): answers and acts on
/// goals. Answers given while devbox is away wait on the phone and go, in
/// order with the acts, when it is back.
library;

import '../proto/messages.dart';
import 'app_state.dart';

/// The question a decision answers, as the board listed it when the person
/// decided.
typedef AskedMark = ({String words, int? at});

sealed class Decision {
  const Decision();
}

/// A decision that answers something an agent waits on.
sealed class AnswerDecision extends Decision {
  const AnswerDecision();
}

/// An answer to the hard-line question of [task] (decision BX). [words] go
/// with a deny: what to do instead.
final class HardLineDecision extends AnswerDecision {
  const HardLineDecision({
    required this.channel,
    required this.task,
    required this.answer,
    required this.asked,
    this.goal,
    this.words = '',
  });

  final String channel;
  final String? goal;
  final String task;
  final HardLineAnswer answer;
  final String words;
  final AskedMark asked;
}

/// A hold lifted with no words, or with [words] as the reply that lifts it.
final class LiftDecision extends AnswerDecision {
  const LiftDecision({required this.channel, required this.task, required this.asked, this.goal, this.words});

  final String channel;

  /// Null for a task of no goal.
  final String? goal;
  final String task;
  final String? words;
  final AskedMark asked;
}

/// An answer to an agent's own prompt; the host checks the episode.
final class PaneDecision extends AnswerDecision {
  const PaneDecision({required this.pane, required this.episode, required this.answer});

  final String pane;
  final int episode;
  final Answer answer;
}

final class GoalDecision extends Decision {
  const GoalDecision({required this.channel, required this.goal, required this.act});

  final String channel;
  final String goal;
  final GoalAct act;
}

/// An answer given while devbox was away. It draws nothing of its own: the
/// canvas reads it and says `sends when back` where it was given. It is the
/// session's: another session, or another host, starts with none. An act on a
/// goal waits as itself, in the canvas queue.
final class Held extends Mutation {
  const Held({required super.id, required this.decision});

  final AnswerDecision decision;

  @override
  bool settledBy(AppState server) => false;

  @override
  Mutation? dropped() => this;

  @override
  Held withDelivery(Delivery delivery, {String? reason}) => this;
}

/// Whether the question [decision] answers still waits as it was, as far as the
/// fleet's summary can tell: false only when it shows the goal and the question
/// gone or changed. What the summary does not list is left to the host.
bool stillAsked(AppState server, AnswerDecision decision) {
  final (String channel, String? goal, String task, AskedMark asked) = switch (decision) {
    HardLineDecision(:final channel, :final goal, :final task, :final asked) => (channel, goal, task, asked),
    LiftDecision(:final channel, :final goal, :final task, :final asked) => (channel, goal, task, asked),
    PaneDecision() => ('', null, '', (words: '', at: null)),
  };
  if (goal == null) return true;
  final summary = server.workspaces
      .map((workspace) => workspace.channel)
      .where((summary) => summary?.id == channel)
      .firstOrNull
      ?.goals
      .where((each) => each.id == goal)
      .firstOrNull;
  if (summary == null) return true;
  final now = summary.questions.where((question) => question.task == task).firstOrNull;
  if (now == null) return false;
  // When it was asked tells one question from the next; its words only where
  // the board cannot say when, as a log and a summary cut them differently.
  return now.at != null && asked.at != null ? now.at == asked.at : now.text == asked.words;
}

/// How a reconnect went for what waited: how many went, and how many answered
/// a question that was no longer the one asked.
final class SentBack {
  const SentBack({required this.seq, required this.sent, required this.stale});

  /// Tells one return from the next.
  final int seq;
  final int sent;
  final int stale;
}
