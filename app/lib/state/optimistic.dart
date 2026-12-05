/// The mutations that draw their effect on the host's state before the host
/// shows it: each looks exactly as the host's own answer will (an opened
/// agent's check gone, an answered question gone, a stopped agent idle, a lead
/// being told again, a lifted hold answered, a closed goal canceled, a
/// setting `current`), and dropping one is its rollback.
library;

import '../proto/messages.dart';
import 'app_state.dart';

final Expando<(Object, Object)> _kept = Expando('mutation slices');

/// [compute] of [input], kept per [owner] while [input] is the same object:
/// a fold over a new server state whose slice did not change hands back the
/// last result, so the screens see the same object (docs/workloop/PERFORMANCE.md rule 3).
O _keep<I extends Object, O extends Object>(Object owner, I input, O Function(I) compute) {
  final kept = _kept[owner];
  if (kept != null && identical(kept.$1, input)) return kept.$2 as O;
  final out = compute(input);
  _kept[owner] = (input, out);
  return out;
}

/// [log] with [rewrite] applied to the entry [id], wherever it is held; [log]
/// itself when [rewrite] changes nothing (it returns null).
ChannelLog _rewrite(ChannelLog log, String id, ChannelEntry? Function(ChannelEntry) rewrite) {
  List<ChannelEntry>? redo(List<ChannelEntry> entries) {
    for (final (i, entry) in entries.indexed) {
      if (_idOf(entry) != id) continue;
      final next = rewrite(entry);
      if (next == null) return null;
      return [...entries]..[i] = next;
    }
    return null;
  }

  final entries = redo(log.entries);
  final older = redo(log.older);
  if (entries == null && older == null) return log;
  return log.copyWith(entries: entries, older: older);
}

String? _idOf(ChannelEntry entry) => switch (entry) {
  ChannelMessage(:final id) || ChannelTask(:final id) || ChannelGoal(:final id) => id,
  ChannelHost() || ChannelUnknown() => null,
};

ChannelEntry? _entry(AppState state, String channel, String id) {
  final log = state.channels[channel];
  if (log == null) return null;
  for (final entry in log.entries.followedBy(log.older)) {
    if (_idOf(entry) == id) return entry;
  }
  return null;
}

/// [state] with [channel]'s log rewritten at [id]; kept per [owner].
AppState _onEntry(
  Object owner,
  AppState state,
  String channel,
  String id,
  ChannelEntry? Function(ChannelEntry) rewrite,
) {
  final channels = _keep(owner, state.channels, (Map<String, ChannelLog> channels) {
    final log = channels[channel];
    if (log == null) return channels;
    final next = _rewrite(log, id, rewrite);
    return identical(next, log) ? channels : {...channels, channel: next};
  });
  return identical(channels, state.channels) ? state : state.copyWith(channels: channels);
}

Hold _answered(Hold hold) => Hold(by: hold.by, text: hold.text, answered: true, at: hold.at);

/// [entry] with its open hold answered; null when it has none open.
ChannelEntry? _liftHold(ChannelEntry entry) => switch (entry) {
  ChannelTask(:final hold?) when !hold.answered => ChannelTask(
    id: entry.id,
    by: entry.by,
    at: entry.at,
    title: entry.title,
    detail: entry.detail,
    state: entry.state,
    holder: entry.holder,
    needs: entry.needs,
    hold: _answered(hold),
    result: entry.result,
    finishedAt: entry.finishedAt,
    goal: entry.goal,
  ),
  ChannelGoal(:final hold?) when !hold.answered => entry.copyWith(hold: _answered(hold)),
  _ => null,
};

/// [goal]'s read-back drawn agreed, as the host will show it, kept per
/// [owner]; a goal whose newer read-back is not this one is left as it is.
AppState readBackAgreed(Object owner, AppState state, String channel, String goal, ReadBack agreed) =>
    _onEntry(owner, state, channel, goal, (entry) => switch (entry) {
          ChannelGoal(:final readback?) when readback.id == agreed.id && readback.agreed == null =>
            entry.copyWith(readback: agreed),
          _ => null,
        });

/// [goal] drawn going again in the log, kept per [owner]: a nudge, a restart
/// or a park ends what the row says of its stall.
AppState goalNotStalled(Object owner, AppState state, String channel, String goal) => _onEntry(
      owner,
      state,
      channel,
      goal,
      (entry) => entry is ChannelGoal && entry.stalled ? entry.copyWith(stalled: false) : null,
    );

/// The open hold of [task] in [channel] drawn answered, kept per [owner].
AppState holdLifted(Object owner, AppState state, String channel, String task) =>
    _onEntry(owner, state, channel, task, _liftHold);

bool _holdLiftedIn(AppState server, String channel, String task) => switch (_entry(server, channel, task)) {
  ChannelTask(:final hold) || ChannelGoal(:final hold) => hold == null || hold.answered,
  _ => false,
};

/// Opening an agent clears its done check (herdr's completion_seq) at once.
/// Opening is idempotent, so a dropped link keeps it and the controller sends
/// it again on the next connection.
final class Opened extends Mutation {
  const Opened({required super.id, required this.pane, required this.completionSeq, super.delivery, super.reason});

  final String pane;
  final int completionSeq;

  @override
  AppState apply(AppState state) {
    final workspaces = _keep(this, state.workspaces, (List<Workspace> workspaces) {
      bool unseen(Pane p) => p.id == pane && !p.seen;
      if (!workspaces.any((w) => w.panes.any(unseen))) return workspaces;
      return [
        for (final w in workspaces)
          w.panes.any(unseen)
              ? w.copyWith(panes: [for (final p in w.panes) unseen(p) ? p.copyWith(seen: true) : p])
              : w,
      ];
    });
    return identical(workspaces, state.workspaces) ? state : state.copyWith(workspaces: workspaces);
  }

  @override
  bool settledBy(AppState server) {
    final p = server.paneById(pane);
    final agent = p?.agent;
    return p == null || agent == null || p.seen || agent.completionSeq != completionSeq;
  }

  @override
  Mutation? dropped() => this;

  @override
  Opened withDelivery(Delivery delivery, {String? reason}) =>
      Opened(id: id, pane: pane, completionSeq: completionSeq, delivery: delivery, reason: reason ?? this.reason);
}

/// An answer to [pane]'s question of [episode]: the question goes at once, as
/// `resolved` takes it. A link that drops, a refusal or the controller's
/// patience running out drops it, and the question is there to answer again
/// (the host checks the episode, so a second answer is safe).
final class AnswerSent extends Mutation {
  const AnswerSent({required super.id, required this.pane, required this.episode, super.delivery, super.reason});

  final String pane;
  final int episode;

  @override
  AppState apply(AppState state) {
    final questions = _keep(
      this,
      state.questions,
      (Map<String, Question> questions) =>
          questions[pane]?.episode == episode ? ({...questions}..remove(pane)) : questions,
    );
    return identical(questions, state.questions) ? state : state.copyWith(questions: questions);
  }

  @override
  bool settledBy(AppState server) => server.questions[pane]?.episode != episode;

  @override
  Mutation? dropped() => null;

  @override
  AnswerSent withDelivery(Delivery delivery, {String? reason}) =>
      AnswerSent(id: id, pane: pane, episode: episode, delivery: delivery, reason: reason ?? this.reason);
}

/// A stop sent to [pane]'s agent: it reads not working at once, so Stop turns
/// back into send. A link that drops or the controller's patience running out
/// drops it, and a harness that ignored the stop reads working again.
final class StopSent extends Mutation {
  const StopSent({required super.id, required this.pane, super.delivery, super.reason});

  final String pane;

  @override
  AppState apply(AppState state) {
    final workspaces = _keep(this, state.workspaces, (List<Workspace> workspaces) {
      bool busy(Pane p) => p.id == pane && p.status == AgentStatus.working;
      if (!workspaces.any((w) => w.panes.any(busy))) return workspaces;
      return [
        for (final w in workspaces)
          w.panes.any(busy) ? w.copyWith(panes: [for (final p in w.panes) busy(p) ? _idle(p) : p]) : w,
      ];
    });
    return identical(workspaces, state.workspaces) ? state : state.copyWith(workspaces: workspaces);
  }

  @override
  bool settledBy(AppState server) => server.paneById(pane)?.status != AgentStatus.working;

  @override
  Mutation? dropped() => null;

  @override
  StopSent withDelivery(Delivery delivery, {String? reason}) =>
      StopSent(id: id, pane: pane, delivery: delivery, reason: reason ?? this.reason);
}

Pane _idle(Pane pane) => switch (pane.agent) {
  final agent? => pane.copyWith(
    kind: AgentKind(
      harness: agent.harness,
      status: AgentStatus.idle,
      completionSeq: agent.completionSeq,
      stateChangeSeq: agent.stateChangeSeq,
    ),
  ),
  null => pane,
};

/// The lead asked to be told again of [notice], which failed (decision CN): it
/// reads as being told at once, so the failed line goes. A link that drops, a
/// refusal or the controller's patience running out brings the line back.
final class TellSent extends Mutation {
  const TellSent({required super.id, required this.notice, super.delivery, super.reason});

  final String notice;

  @override
  AppState apply(AppState state) {
    final notices = _keep(this, state.notices, (Map<String, LeadNotice> notices) {
      final failed = notices[notice];
      if (failed == null || failed.state is! NoticeFailed) return notices;
      return {...notices, notice: _telling(failed)};
    });
    return identical(notices, state.notices) ? state : state.copyWith(notices: notices);
  }

  @override
  bool settledBy(AppState server) => server.notices[notice]?.state is! NoticeFailed;

  @override
  Mutation? dropped() => null;

  @override
  TellSent withDelivery(Delivery delivery, {String? reason}) =>
      TellSent(id: id, notice: notice, delivery: delivery, reason: reason ?? this.reason);
}

LeadNotice _telling(LeadNotice notice) => LeadNotice(
  id: notice.id,
  pane: notice.pane,
  at: notice.at,
  text: notice.text,
  goal: notice.goal,
  task: notice.task,
  lead: notice.lead,
  leadName: notice.leadName,
  state: const NoticeTelling(),
);

/// A hold being lifted with no words: the hold reads answered at once. Its
/// `resumed` can come before the log says so, so once [acked] it keeps drawing
/// until the log shows the hold lifted.
final class HoldResume extends Mutation {
  const HoldResume({
    required int request,
    required this.channel,
    required this.task,
    String? failure,
    this.acked = false,
  }) : super(id: request, delivery: failure == null ? Delivery.sending : Delivery.failed, reason: failure);

  /// The phone's own id, echoed by `resumed` / `resume_failed`.
  int get request => id;
  final String channel;
  final String task;
  final bool acked;

  /// Why it was not lifted.
  String? get failure => delivery == Delivery.failed ? reason : null;

  HoldResume get taken => HoldResume(request: request, channel: channel, task: task, acked: true);

  @override
  AppState apply(AppState state) => holdLifted(this, state, channel, task);

  @override
  bool settledBy(AppState server) => _holdLiftedIn(server, channel, task);

  @override
  Mutation? dropped() => acked ? this : null;

  @override
  HoldResume withDelivery(Delivery delivery, {String? reason}) => HoldResume(
    request: request,
    channel: channel,
    task: task,
    failure: delivery == Delivery.failed ? reason ?? this.reason : null,
    acked: acked,
  );
}

/// A goal this phone asked to close (decision BO): the goal reads canceled,
/// closed by you, at once. `goal_closed` can come before the feed says so,
/// so once [acked] it keeps drawing until the feed ends the goal.
final class GoalClose extends Mutation {
  const GoalClose({
    required int request,
    required this.channel,
    required this.goal,
    String? failure,
    this.acked = false,
  }) : super(id: request, delivery: failure == null ? Delivery.sending : Delivery.failed, reason: failure);

  /// The phone's own id, echoed by `goal_closed` / `close_goal_failed`.
  int get request => id;
  final String channel;
  final String goal;
  final bool acked;

  /// Why it was not closed.
  String? get failure => delivery == Delivery.failed ? reason : null;

  GoalClose get taken => GoalClose(request: request, channel: channel, goal: goal, acked: true);

  @override
  AppState apply(AppState state) => _onEntry(
    this,
    state,
    channel,
    goal,
    (entry) => switch (entry) {
      ChannelGoal() when !entry.isFinished => entry.copyWith(state: TaskState.canceled, closed: const GoalClosedByYou()),
      _ => null,
    },
  );

  @override
  bool settledBy(AppState server) => switch (_entry(server, channel, goal)) {
    ChannelGoal(:final isFinished) => isFinished,
    _ => false,
  };

  /// One the host took stays until the feed shows it; one in flight did not land.
  @override
  Mutation? dropped() =>
      acked || delivery == Delivery.failed ? this : withDelivery(Delivery.failed, reason: 'the connection dropped');

  @override
  GoalClose withDelivery(Delivery delivery, {String? reason}) => GoalClose(
    request: request,
    channel: channel,
    goal: goal,
    failure: delivery == Delivery.failed ? reason ?? this.reason : null,
    acked: acked,
  );
}

/// A channel setting this phone sent: the picked [choice] reads `current` at
/// once. The host answers a set with `channel_settings_set` and then the fresh
/// settings, which is when an [acked] one goes. A null [choice] goes back to
/// the host's default, which the phone cannot know, so it draws nothing.
final class RoleSet extends Mutation {
  const RoleSet({
    required int request,
    required this.channel,
    required this.role,
    this.choice,
    String? failure,
    this.acked = false,
  }) : super(id: request, delivery: failure == null ? Delivery.sending : Delivery.failed, reason: failure);

  /// The phone's own id, echoed by `channel_settings_set` / `set_channel_settings_failed`.
  int get request => id;
  final String channel;
  final AgentRole role;
  final RoleChoice? choice;
  final bool acked;

  /// Why the host did not take it.
  String? get failure => delivery == Delivery.failed ? reason : null;

  RoleSet get taken => RoleSet(request: request, channel: channel, role: role, choice: choice, acked: true);

  @override
  AppState apply(AppState state) {
    final chosen = choice;
    if (chosen == null) return state;
    final all = _keep(this, state.channelRoles, (Map<String, ChannelRoles> all) {
      final roles = all[channel];
      if (roles == null) return all;
      final setting = RoleSetting(choice: chosen, own: true);
      return {
        ...all,
        channel: switch (role) {
          AgentRole.lead => ChannelRoles(lead: setting, workers: roles.workers),
          AgentRole.workers => ChannelRoles(lead: roles.lead, workers: setting),
        },
      };
    });
    return identical(all, state.channelRoles) ? state : state.copyWith(channelRoles: all);
  }

  /// The fresh settings after the ack say what took; the reducer drops it then.
  @override
  bool settledBy(AppState server) => false;

  @override
  Mutation? dropped() => delivery == Delivery.failed ? this : null;

  @override
  RoleSet withDelivery(Delivery delivery, {String? reason}) => RoleSet(
    request: request,
    channel: channel,
    role: role,
    choice: choice,
    failure: delivery == Delivery.failed ? reason ?? this.reason : null,
    acked: acked,
  );
}
