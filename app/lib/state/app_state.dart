/// The app's state and the pure reducer over gateway messages.
///
/// Nothing here touches I/O: the gateway client turns sockets into
/// [ServerEvent]s and this turns them into the state the screens draw.
library;

import '../proto/messages.dart';

/// How the link to the host is doing, in the words the design uses.
enum Connection {
  /// First attempt, nothing was live yet.
  connecting,

  /// The gateway answered; `// devbox` is quiet and normal.
  live,

  /// An attempt is in flight after a drop: `// reconnecting …`.
  reconnecting,

  /// Backoff after a failed attempt: `// offline`, with Retry now.
  offline,
}

sealed class AppEvent {
  const AppEvent();
}

final class ServerEvent extends AppEvent {
  const ServerEvent(this.msg);

  final ServerMsg msg;
}

final class ConnectionEvent extends AppEvent {
  const ConnectionEvent(this.connection, {this.nextTry});

  final Connection connection;

  /// Set while [Connection.offline]: when the next attempt happens.
  final Duration? nextTry;
}

final class AppState {
  const AppState({
    this.connection = Connection.connecting,
    this.nextTry,
    this.revision = 0,
    this.workspaces = const [],
    this.questions = const {},
    this.turns = const {},
    this.host = '',
    this.session = '',
    this.mirrorArgv = const [],
    this.refused,
    this.lastSeenAt,
  });

  final Connection connection;

  /// Time left before the next attempt, while [Connection.offline].
  final Duration? nextTry;

  /// Highest host revision applied; older changes are dropped.
  final int revision;
  final List<Workspace> workspaces;

  /// The open question per pane, keyed by pane id; one episode at a time.
  final Map<String, Question> questions;

  /// Zen turns per pane.
  final Map<String, List<Turn>> turns;

  final String host;
  final String session;
  final List<String> mirrorArgv;
  final String? refused;

  /// When the fleet was last applied, for `last seen …`.
  final DateTime? lastSeenAt;

  bool get hasFleet => workspaces.isNotEmpty;

  Iterable<Pane> get panes sync* {
    for (final w in workspaces) {
      yield* w.panes;
    }
  }

  Iterable<Pane> get agents => panes.where((p) => p.agent != null);

  int get blockedCount =>
      agents.where((p) => p.status == AgentStatus.blocked).length;

  Pane? paneById(String id) {
    for (final p in panes) {
      if (p.id == id) return p;
    }
    return null;
  }

  Workspace? workspaceOf(String paneId) {
    for (final w in workspaces) {
      if (w.panes.any((p) => p.id == paneId)) return w;
    }
    return null;
  }

  Question? questionFor(String paneId) {
    final q = questions[paneId];
    if (q == null) return null;
    // A late question from an older episode must not outlive its pane state.
    final pane = paneById(paneId);
    if (pane != null) {
      final agent = pane.agent;
      if (agent != null && agent.stateChangeSeq != q.episode) return null;
    }
    return q;
  }

  AppState copyWith({
    Connection? connection,
    Duration? nextTry,
    bool clearNextTry = false,
    int? revision,
    List<Workspace>? workspaces,
    Map<String, Question>? questions,
    Map<String, List<Turn>>? turns,
    String? host,
    String? session,
    List<String>? mirrorArgv,
    String? refused,
    bool clearRefused = false,
    DateTime? lastSeenAt,
  }) =>
      AppState(
        connection: connection ?? this.connection,
        nextTry: clearNextTry ? null : nextTry ?? this.nextTry,
        revision: revision ?? this.revision,
        workspaces: workspaces ?? this.workspaces,
        questions: questions ?? this.questions,
        turns: turns ?? this.turns,
        host: host ?? this.host,
        session: session ?? this.session,
        mirrorArgv: mirrorArgv ?? this.mirrorArgv,
        refused: clearRefused ? null : refused ?? this.refused,
        lastSeenAt: lastSeenAt ?? this.lastSeenAt,
      );
}

/// Applies one event. Pure: same state and event, same result.
AppState reduce(AppState state, AppEvent event) => switch (event) {
      ConnectionEvent() => state.copyWith(
          connection: event.connection,
          nextTry: event.nextTry,
          clearNextTry: event.nextTry == null,
        ),
      ServerEvent() => _reduceMsg(state, event.msg),
    };

AppState _reduceMsg(AppState state, ServerMsg msg) {
  switch (msg) {
    case Welcome():
      // A new connection starts a new revision series; the Fleet that follows replaces all.
      return state.copyWith(
        host: msg.host,
        session: msg.session,
        mirrorArgv: msg.mirrorArgv,
        revision: 0,
        connection: Connection.live,
        clearNextTry: true,
      );
    case FleetMsg():
      if (msg.fleet.revision < state.revision) return state;
      return state.copyWith(
        revision: msg.fleet.revision,
        workspaces: msg.fleet.workspaces,
        lastSeenAt: DateTime.now(),
      );
    case ChangedMsg():
      if (msg.revision <= state.revision) return state;
      final index = state.workspaces.indexWhere((w) => w.id == msg.workspace);
      if (index < 0) return state;
      final workspace = state.workspaces[index];
      final panes = [...workspace.panes];
      final at = panes.indexWhere((p) => p.id == msg.pane.id);
      if (at < 0) {
        panes.add(msg.pane);
      } else {
        panes[at] = msg.pane;
      }
      final workspaces = [...state.workspaces];
      workspaces[index] = workspace.copyWith(panes: panes);
      return state.copyWith(revision: msg.revision, workspaces: workspaces);
    case GoneMsg():
      if (msg.revision <= state.revision) return state;
      final workspaces = [
        for (final w in state.workspaces)
          w.copyWith(panes: w.panes.where((p) => p.id != msg.pane).toList(growable: false)),
      ];
      final questions = {...state.questions}..remove(msg.pane);
      final turns = {...state.turns}..remove(msg.pane);
      return state.copyWith(
        revision: msg.revision,
        workspaces: workspaces,
        questions: questions,
        turns: turns,
      );
    case AskedMsg():
      final existing = state.questions[msg.question.pane];
      if (existing != null && existing.episode > msg.question.episode) return state;
      return state.copyWith(questions: {...state.questions, msg.question.pane: msg.question});
    case ResolvedMsg():
      final existing = state.questions[msg.pane];
      if (existing == null || existing.episode != msg.episode) return state;
      return state.copyWith(questions: {...state.questions}..remove(msg.pane));
    case TurnsMsg():
      final current = state.turns[msg.pane] ?? const <Turn>[];
      final kept = msg.from >= current.length ? current : current.sublist(0, msg.from);
      final next = [...kept, ...msg.turns];
      return state.copyWith(turns: {...state.turns, msg.pane: next});
    case RefusedMsg():
      return state.copyWith(refused: msg.reason);
  }
}

/// The answer to send for a pane, carrying the episode its question belongs to.
/// Null when the pane is not blocked any more, so a stale tap sends nothing.
AnswerMsg? answerMessage(AppState state, String paneId, Answer answer) {
  final question = state.questionFor(paneId);
  if (question == null) return null;
  return AnswerMsg(pane: paneId, episode: question.episode, answer: answer);
}

/// Clears the done check locally as well, so Home does not wait for the echo.
AppState markOpened(AppState state, String paneId) {
  final pane = state.paneById(paneId);
  final agent = pane?.agent;
  if (pane == null || agent == null || pane.seen) return state;
  final workspaces = [
    for (final w in state.workspaces)
      w.copyWith(
        panes: [
          for (final p in w.panes) p.id == paneId ? p.copyWith(seen: true) : p,
        ],
      ),
  ];
  return state.copyWith(workspaces: workspaces);
}
