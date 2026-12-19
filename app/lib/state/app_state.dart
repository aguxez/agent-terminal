/// The app's state and the pure reducer over gateway messages.
///
/// Nothing here touches I/O: the gateway client turns sockets into
/// [ServerEvent]s and this turns them into the state the screens draw.
library;

import 'dart:math' as math;

import '../proto/messages.dart';
import 'canvas_acts.dart';
import 'canvas_decisions.dart';
import 'media.dart';
import 'mutations.dart';
import 'optimistic.dart';

export 'canvas_decisions.dart';
export 'mutations.dart';
export 'optimistic.dart';

/// How the link to the host is doing, in the words the design uses.
enum Connection {
  /// First attempt, nothing was live yet.
  connecting,

  /// The gateway answered; `// devbox` is quiet and normal.
  live,

  /// An attempt is in flight after a drop: `// reconnecting …`.
  reconnecting,

  /// Backoff after a failed attempt: `// offline` on Home, `offline · next try Ns` in the terminal, with Retry now.
  offline,
}

final _spaces = RegExp(r'\s+');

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

/// Where a prompt sent from this phone stands until the host shows it.
enum Delivery {
  /// Left the phone; not in the host's turns yet.
  sending,

  /// The link dropped and came back; the next turns from the host decide.
  checking,

  /// The host's turns after a reconnect did not have it: it may never have arrived.
  unconfirmed,

  /// The message never reached the agent: a photo or video did not reach
  /// the host, or the host could not hand the message over.
  failed,
}

/// A prompt the user sent that the host's turns do not show yet: a mutation
/// drawn as its own block after the turns, never written into them.
final class PendingPrompt extends Mutation {
  const PendingPrompt({
    required super.id,
    required this.pane,
    required this.text,
    required this.at,
    super.delivery,
    this.media = const [],
    this.uploaded = 0,
    super.reason,
  });

  final String pane;
  final String text;

  /// Unix seconds, the phone's clock.
  final int at;
  final List<Attachment> media;

  /// Share of the media's bytes the host has, 0 to 1.
  final double uploaded;

  PendingPrompt _with({Delivery? delivery, double? uploaded, String? reason}) => PendingPrompt(
        id: id,
        pane: pane,
        text: text,
        at: at,
        delivery: delivery ?? this.delivery,
        media: media,
        uploaded: uploaded ?? this.uploaded,
        reason: reason ?? this.reason,
      );

  @override
  PendingPrompt withDelivery(Delivery delivery, {String? reason}) => _with(delivery: delivery, reason: reason);

  PendingPrompt withUploaded(double uploaded) => _with(uploaded: uploaded);

  PendingPrompt failed(String reason) => _with(delivery: Delivery.failed, reason: reason);

  /// A failed message stays in the log with its retry.
  @override
  bool get appliesWhenFailed => true;

  @override
  bool settledBy(AppState server) {
    final turns = server.turns[pane];
    return turns != null && shownIn(turns);
  }

  /// The link dropping decides nothing: the next `welcome` makes it checking.
  @override
  Mutation? dropped() => this;

  /// The host shows this prompt: queued, or stored no earlier than it was sent.
  /// Matched by time, not by count: the host sends a sliding window, so an
  /// older identical prompt ("yes") can leave it as the new one arrives. The
  /// queue dock is read off the screen, clipped to the pane width.
  bool shownIn(List<Turn> turns) {
    final sent = squash(text);
    final ids = [for (final m in media) m.id];
    return turns.any((turn) {
      if (turn is! YouTurn) return false;
      if (ids.isNotEmpty && !_sameIds(ids, turn.media)) return false;
      if (turn.queued) return sent.isEmpty ? ids.isNotEmpty : heldAs(text, turn);
      return (turn.at ?? 0) >= at - clockSlack && squash(turn.text).contains(sent);
    });
  }

  /// [text] is what the harness holds in [queued]: the queue dock clips it to
  /// the pane width, so it matches by its head. [whole] asks that an unclipped
  /// one (no …) match all of it.
  static bool heldAs(String text, YouTurn queued, {bool whole = false}) {
    final shown = squash(queued.text);
    final clipped = shown.endsWith('…');
    final head = clipped ? shown.substring(0, shown.length - 1).trimRight() : shown;
    if (head.isEmpty) return false;
    final sent = squash(text);
    return whole && !clipped ? sent == head : sent.startsWith(head);
  }

  /// The same prompt across updates: [at] is its identity, as in [withDelivery].
  bool sameAs(PendingPrompt other) => other.at == at && other.text == text;

  /// [text] as your messages are compared: the harness keeps its words, not
  /// its spacing.
  static String squash(String text) => text.trim().replaceAll(_spaces, ' ');

  static bool _sameIds(List<String> ids, List<Media> media) {
    if (ids.length != media.length) return false;
    for (var i = 0; i < ids.length; i++) {
      if (ids[i] != media[i].id) return false;
    }
    return true;
  }

  /// Phone and host clocks are both NTP-synced; this covers what they drift.
  static const clockSlack = 30;
}

/// An agent start the host has not answered yet. The host may take tens of
/// seconds to have the agent running, so only an answer or a dropped
/// connection ends it.
final class AgentStart {
  const AgentStart({required this.request, required this.workspace, required this.kind});

  /// The phone's own id, echoed by the host's `started` / `start_failed`.
  final int request;
  final String workspace;
  final String kind;
}

/// The start the host refused, kept until the menu that shows it goes away.
final class StartFailure {
  const StartFailure({required this.kind, required this.reason});

  final String kind;

  /// The host's own words, shown in a code tile.
  final String reason;
}

/// One terminate from the agent peek. [name] (`hermes 01`) is kept because
/// the pane leaves the fleet before the host answers.
sealed class Termination {
  const Termination({required this.pane, required this.name});

  final String pane;
  final String name;
}

/// Sent; the host has not answered yet.
final class TerminateSent extends Termination {
  const TerminateSent({required this.request, required super.pane, required super.name});

  /// The phone's own id, echoed by the host's `terminated` / `terminate_failed`.
  final int request;
}

final class TerminateDone extends Termination {
  const TerminateDone({required super.pane, required super.name});
}

final class TerminateRefused extends Termination {
  const TerminateRefused({required this.reason, required super.pane, required super.name});

  /// The host's own words, shown in a code tile.
  final String reason;
}

/// Where this phone's push registration with the host stands (decision AL).
sealed class PushState {
  const PushState();
}

/// Nothing asked yet, or the host was never told.
final class PushUnregistered extends PushState {
  const PushUnregistered();
}

/// Sent; the host has not answered yet.
final class PushRegistering extends PushState {
  const PushRegistering(this.request);

  /// The phone's own id, echoed by `push_registered` / `push_failed`.
  final int request;
}

final class PushRegistered extends PushState {
  const PushRegistered();
}

/// The host refused the registration, in its own words.
final class PushFailed extends PushState {
  const PushFailed(this.reason);

  final String reason;
}

/// This host has no push support: nothing to fix on the phone, and no point
/// asking again on this connection.
final class PushUnsupported extends PushState {
  const PushUnsupported();
}

/// A workspace closure keeps its name after the workspace leaves the fleet.
sealed class WorkspaceClosure {
  const WorkspaceClosure({required this.workspace, required this.name});

  final String workspace;
  final String name;
}

/// Sent; the host has not answered yet.
final class CloseWorkspaceSent extends WorkspaceClosure {
  const CloseWorkspaceSent({required this.request, required super.workspace, required super.name});

  /// The phone's own id, echoed by the host's close response.
  final int request;
}

final class CloseWorkspaceDone extends WorkspaceClosure {
  const CloseWorkspaceDone({required super.workspace, required super.name});
}

final class CloseWorkspaceRefused extends WorkspaceClosure {
  const CloseWorkspaceRefused({required this.reason, required super.workspace, required super.name});

  /// The host's own words, shown in a code tile.
  final String reason;
}

/// One New workspace from the Home menu, until the next one starts.
sealed class Creation {
  const Creation();
}

/// Sent; the host has not answered yet.
final class CreateSent extends Creation {
  const CreateSent({required this.request});

  /// The phone's own id, echoed by `workspace_created` / `create_workspace_failed`.
  final int request;
}

/// The host made [workspace]; Home marks its row once.
final class CreateDone extends Creation {
  const CreateDone({required this.workspace});

  final String workspace;
}

final class CreateRefused extends Creation {
  const CreateRefused({required this.reason});

  /// The host's own words, shown in a code tile.
  final String reason;
}

/// One New worktree from a workspace menu, until the next menu opens.
sealed class WorktreeCreation {
  const WorktreeCreation({required this.workspace});

  /// The main checkout it branches.
  final String workspace;
}

/// Sent; the host has not answered yet.
final class WorktreeSent extends WorktreeCreation {
  const WorktreeSent({required this.request, required super.workspace, this.start});

  /// The phone's own id, echoed by `worktree_created` / `create_worktree_failed`.
  final int request;

  /// The launcher's kind to start in it; null for only a shell.
  final String? start;
}

/// The host made [made]. With an agent asked for, it runs in [pane], or
/// [startFailed] says why it does not.
final class WorktreeDone extends WorktreeCreation {
  const WorktreeDone({required super.workspace, required this.made, this.start, this.pane, this.startFailed});

  final String made;
  final String? start;
  final String? pane;
  final String? startFailed;
}

final class WorktreeRefused extends WorktreeCreation {
  const WorktreeRefused({required super.workspace, required this.reason});

  /// The host's or git's own words, shown in a code tile.
  final String reason;
}

/// A pane's status bar and when the phone read it, so the clock can count on.
final class Working {
  const Working({required this.busy, required this.readAt});

  final Busy busy;
  final DateTime readAt;

  /// Seconds into the turn at [now]; null when the bar shows no clock.
  int? elapsedAt(DateTime now) {
    final elapsed = busy.elapsed;
    if (elapsed == null) return null;
    return elapsed + math.max(0, now.difference(readAt).inSeconds);
  }
}

/// One channel's log as the host sent it (decision BG).
final class ChannelLog {
  const ChannelLog({
    this.entries = const [],
    this.failure,
    this.older = const [],
    this.start = false,
    this.olderFailure,
  });

  /// The newest page, as the host indexes it: its batches' `from` count here.
  final List<ChannelEntry> entries;

  /// Why the host could not serve it, until the next batch: no board, or a
  /// board that is not answering.
  final String? failure;

  /// Pages read before [entries] (decision BN), oldest first. Kept apart, so
  /// the host's `from` keeps meaning an index into [entries].
  final List<ChannelEntry> older;

  /// What is held begins at the channel's first message: nothing older to read.
  final bool start;

  /// Why the page before [older] did not come, until it is asked for again.
  final String? olderFailure;

  /// Everything held, in the board's order: older pages, then the newest.
  List<ChannelEntry> get held => [...older, ...entries];

  /// The board id of the oldest message held, which the next older page
  /// comes before; null while nothing is held.
  String? get oldestId {
    for (final entry in held) {
      switch (entry) {
        case ChannelMessage(:final id):
          return id;
        case ChannelTask(:final id):
          return id;
        case ChannelGoal(:final id):
          return id;
        case ChannelHost() || ChannelUnknown():
          continue;
      }
    }
    return null;
  }

  ChannelLog copyWith({
    List<ChannelEntry>? entries,
    String? Function()? failure,
    List<ChannelEntry>? older,
    bool? start,
    String? Function()? olderFailure,
  }) =>
      ChannelLog(
        entries: entries ?? this.entries,
        failure: failure == null ? this.failure : failure(),
        older: older ?? this.older,
        start: start ?? this.start,
        olderFailure: olderFailure == null ? this.olderFailure : olderFailure(),
      );

  /// Entries in the order the log draws them: a finished task's line moves to
  /// when it finished ([ChannelTask.finishedAt]), everything else stays where
  /// the board put it.
  List<ChannelEntry> get ordered {
    final indexed = [for (final (i, e) in held.indexed) (i: i, e: e)];
    indexed.sort((a, b) {
      final byTime = logTime(a.e).compareTo(logTime(b.e));
      return byTime != 0 ? byTime : a.i.compareTo(b.i);
    });
    return [for (final it in indexed) it.e];
  }

  /// Where [entry] sits in the drawn log, in Unix seconds.
  static int logTime(ChannelEntry entry) =>
      entry is ChannelTask ? entry.finishedAt ?? entry.at : entry.at;
}

/// A message this phone posted to a channel, until the board shows it: a
/// mutation drawn as its own block in the log, never written into it.
final class PendingPost extends Mutation {
  const PendingPost({
    required int request,
    required this.channel,
    required this.text,
    this.thread,
    this.resume = false,
    super.delivery,
    super.reason,
    this.postedId,
    this.media = const [],
    this.uploaded = 0,
    this.at,
    this.terms,
    this.agrees,
    this.hardline,
    this.notes = const [],
    this.origin,
  }) : super(id: request);

  /// The phone's own id, echoed by `posted` / `post_failed`.
  int get request => id;
  final String channel;
  final String text;

  /// The task it replies in; null at the top level.
  final String? thread;

  /// The reply lifts the hold of [thread].
  final bool resume;

  /// The board's id once `Posted` named it: the block stays until the log has it.
  final String? postedId;

  /// What rides with it, drawn in its block as zen draws a prompt's (decision BI).
  final List<Attachment> media;

  /// When it left, in Unix seconds on the phone's clock; null when unknown.
  final int? at;

  /// Share of the media's bytes the host has, 0 to 1.
  final double uploaded;

  /// At the top level: the goal's terms (decision BX), drawn as its caption.
  final GoalTerms? terms;

  /// In a goal's thread: Looks right to this read-back, at its time here.
  final ReadBack? agrees;

  /// In a goal's thread: the answer to the hard-line question of [thread].
  final HardLineAnswer? hardline;

  /// At the top level: the notes the goal was gathered from.
  final List<String> notes;

  /// The request this one sends again; null on a first try.
  final int? origin;

  /// What the canvas calls the goal a top-level post makes, until the host
  /// numbers it: the same across its retries.
  String get goalName => 'g${origin ?? request}';

  /// A goal that, as far as this phone knows, the board does not have: it never
  /// took it, or the link came back and nothing shows it did.
  bool notSent(Connection connection) =>
      delivery == Delivery.failed || delivery == Delivery.unconfirmed && connection == Connection.live;

  PendingPost _with({Delivery? delivery, String? reason, String? postedId, double? uploaded}) => PendingPost(
        request: request,
        channel: channel,
        text: text,
        thread: thread,
        resume: resume,
        delivery: delivery ?? this.delivery,
        reason: reason ?? this.reason,
        postedId: postedId ?? this.postedId,
        media: media,
        uploaded: uploaded ?? this.uploaded,
        at: at,
        terms: terms,
        agrees: agrees,
        hardline: hardline,
        notes: notes,
        origin: origin,
      );

  @override
  PendingPost withDelivery(Delivery delivery, {String? reason}) => _with(delivery: delivery, reason: reason);

  PendingPost failed(String reason) => _with(delivery: Delivery.failed, reason: reason);

  /// The board has it. An unconfirmed post whose ack came late is sent after all.
  PendingPost posted(String id) =>
      _with(postedId: id, delivery: delivery == Delivery.unconfirmed ? Delivery.sending : null);

  /// Whether the board's id for it is known: it reached the board, and only
  /// the log's showing it is left.
  bool get acked => postedId != null;

  PendingPost withUploaded(double uploaded) => _with(uploaded: uploaded);

  /// A failed post stays in the log with its retry.
  @override
  bool get appliesWhenFailed => true;

  /// The reply that lifts [thread]'s hold draws it answered, as a resume does,
  /// until it fails.
  @override
  AppState apply(AppState state) {
    final task = thread;
    if (task == null || delivery == Delivery.failed) return state;
    if (agrees case final agreed?) return readBackAgreed(this, state, channel, task, agreed);
    // A hard-line answer brings the next question at once; one that may not
    // have arrived puts its question back.
    if (!resume && (hardline == null || delivery == Delivery.unconfirmed)) return state;
    return holdLifted(this, state, channel, task);
  }

  /// A top-level post lands once the host shows it as a goal or a task: the
  /// board takes it as a message first, which the canvas does not draw.
  @override
  bool settledBy(AppState server) {
    final id = postedId;
    final entries = server.channels[channel]?.entries ?? const <ChannelEntry>[];
    if (id == null) {
      final unsure = delivery == Delivery.unconfirmed || delivery == Delivery.checking;
      return unsure && _shownUnacked(entries);
    }
    if (thread == null) return _goalShown(server, entries, id) && !_notesLoose(server);
    // A Looks right stays drawn until the goal itself reads agreed, which the
    // host writes just after the reply lands.
    if (agrees case final agreed?) {
      final shown = entries.any((e) => e is ChannelGoal && e.id == thread && e.readback?.id == agreed.id && e.readback?.agreed != null);
      if (!shown) return false;
    }
    // A hard-line answer stays drawn until the host has lifted its question,
    // which it does just after the reply lands.
    if (hardline != null) {
      final reply = entries.whereType<ChannelMessage>().where((e) => e.id == id).firstOrNull;
      return reply != null && !entries.any((e) => _stillAsks(e, reply.at));
    }
    return entries.any((e) => switch (e) {
          ChannelMessage() => e.id == id,
          ChannelTask() => e.id == id,
          ChannelGoal() => e.id == id,
          ChannelHost() || ChannelUnknown() => false,
        });
  }

  bool _goalShown(AppState server, List<ChannelEntry> entries, String id) =>
      entries.any((e) => (e is ChannelGoal && e.id == id) || (e is ChannelTask && e.id == id)) ||
      server.workspaces.any((w) => w.channel?.id == channel && (w.channel!.goals.any((goal) => goal.id == id)));

  /// The canvas still lists a gathered note as loose or a gathered thought:
  /// letting the post go now would draw it back for a moment.
  bool _notesLoose(AppState server) {
    final canvas = server.canvases[channel];
    if (canvas == null) return false;
    return canvas.notes.any((note) => note.goal == null && notes.contains(note.id)) ||
        canvas.thoughts.any((thought) => notes.contains(thought.id));
  }

  /// The goal in [entries] that is this top-level post, where the board's
  /// answer naming it has not come.
  String? goalAmong(List<ChannelEntry> entries) =>
      thread != null || postedId != null ? null : entries.whereType<ChannelGoal>().where(_isMine).firstOrNull?.id;

  /// Whether [entry] is [thread] still holding a question older than [answered].
  bool _stillAsks(ChannelEntry entry, int answered) => switch (entry) {
        ChannelTask(:final id, :final hold?) || ChannelGoal(:final id, :final hold?) =>
          id == thread && !hold.answered && (hold.at ?? 0) < answered,
        _ => false,
      };

  /// An unconfirmed post whose ack was lost may still be on the board: the log
  /// holds your words in this thread, no earlier than it was sent (the same
  /// match a prompt makes of the host's turns).
  bool _shownUnacked(List<ChannelEntry> entries) => entries.any(_isMine);

  bool _isMine(ChannelEntry e) {
    final sent = PendingPrompt.squash(text);
    if ((sent.isEmpty && media.isEmpty) || hardline != null) return false;
    final from = (at ?? 0) - PendingPrompt.clockSlack;
    final ids = [for (final m in media) m.id];
    return switch (e) {
      ChannelMessage() =>
        thread != null &&
        e.by is YouAuthor &&
        e.thread == thread &&
        e.at >= from &&
        PendingPrompt.squash(e.text) == sent &&
        (ids.isEmpty || PendingPrompt._sameIds(ids, e.media)),
      ChannelGoal() =>
        thread == null &&
        e.by is YouAuthor &&
        e.at >= from &&
        PendingPrompt.squash(e.text) == sent &&
        (ids.isEmpty || PendingPrompt._sameIds(ids, e.media)),
      ChannelTask() || ChannelHost() || ChannelUnknown() => false,
    };
  }

  /// What was sending may or may not have reached the board; one the board
  /// named is there, and the log will show it.
  @override
  Mutation? dropped() => delivery == Delivery.sending && !acked ? withDelivery(Delivery.unconfirmed) : this;
}

/// What each role of a channel starts on from its next goal (decision BO),
/// as the host last said.
final class ChannelRoles {
  const ChannelRoles({required this.lead, required this.workers});

  final RoleSetting lead;
  final RoleSetting workers;

  RoleSetting of(AgentRole role) => switch (role) {
        AgentRole.lead => lead,
        AgentRole.workers => workers,
      };
}

/// The models and reasoning efforts the host read for a harness; with
/// [failed], the host file's list and why the harness's own could not be read.
final class HarnessModels {
  const HarnessModels({required this.models, this.efforts, this.failed});

  final List<HarnessModel> models;
  final Efforts? efforts;
  final String? failed;
}

/// A channel's settings this phone asked for, until the host answers. The
/// host answers a file it cannot read with a bare `Refused`, so a refusal
/// while this is open is its answer (decision BR).
final class SettingsRead {
  const SettingsRead({required this.channel, this.failure});

  final String channel;

  /// Why the host could not read its settings file.
  final String? failure;
}

final class AppState {
  const AppState({
    this.connection = Connection.connecting,
    this.nextTry,
    this.revision = 0,
    this.fleetKnown = false,
    this.workspaces = const [],
    this.questions = const {},
    this.turns = const {},
    this.synced = const {},
    this.working = const {},
    this.subagents = const {},
    this.processes = const {},
    this.host = '',
    this.session = '',
    this.mirrorArgv = const [],
    this.phoneSizing = false,
    this.goalDoneNotes = false,
    this.launchers = const [],
    this.commands = const {},
    this.starting,
    this.startFailure,
    this.startedPane,
    this.termination,
    this.workspaceClosure,
    this.creation,
    this.worktree,
    this.refused,
    this.push = const PushUnregistered(),
    this.lastSeenAt,
    this.sessions,
    this.sessionSwitch,
    this.channels = const {},
    this.canvases = const {},
    this.canvasNames = const {},
    this.sentBack,
    this.channelRoles = const {},
    this.harnessModels = const {},
    this.settingsRead,
    this.joined = const {},
    this.notices = const {},
    this.mutations = Mutations.empty,
  });

  final Connection connection;

  /// Time left before the next attempt, while [Connection.offline].
  final Duration? nextTry;

  /// Highest host revision applied; older changes are dropped.
  final int revision;

  /// A fleet arrived on this connection. Until then an empty [workspaces]
  /// means "not told yet", not "herdr has none".
  final bool fleetKnown;
  final List<Workspace> workspaces;

  /// The open question per pane, keyed by pane id; one episode at a time.
  final Map<String, Question> questions;

  /// Zen turns per pane.
  final Map<String, List<Turn>> turns;

  /// Prompts sent per pane that [turns] does not show yet, oldest first: the
  /// [PendingPrompt]s in [mutations], the same map while they are the same.
  Map<String, List<PendingPrompt>> get pending => mutations.derive(#pending, _pendingOf, _samePending);

  /// Panes whose turns arrived on the current connection since they were last
  /// asked for. A watched pane outside it is syncing: what it shows may be stale.
  final Set<String> synced;

  /// The status bar of each watched pane with a turn running.
  final Map<String, Working> working;

  /// The subagents of each watched pane that runs any.
  final Map<String, Subagents> subagents;

  /// The background processes of each watched pane that runs any.
  final Map<String, Processes> processes;

  final String host;
  final String session;
  final List<String> mirrorArgv;
  final bool phoneSizing;

  /// The host's `welcome` said it sends a note when a goal is done.
  final bool goalDoneNotes;

  /// The agents the host can start, as its `welcome` listed them.
  final List<Launcher> launchers;

  /// Each harness's slash list, keyed by harness name; a harness absent here gets no list.
  final Map<String, List<SlashCommand>> commands;
  final AgentStart? starting;
  final StartFailure? startFailure;

  /// The pane a `started` answered, until the app has opened its terminal.
  final String? startedPane;

  /// The peek's terminate, until the next peek opens.
  final Termination? termination;
  final WorkspaceClosure? workspaceClosure;

  /// The Home menu's New workspace, until the next one starts.
  final Creation? creation;

  /// The workspace menu's New worktree, until the next menu opens.
  final WorktreeCreation? worktree;
  final String? refused;

  /// This phone's push registration with the host, until the next connection.
  final PushState push;

  /// When the fleet was last applied, for `last seen …`.
  final DateTime? lastSeenAt;

  /// The host's running herdr sessions as it last listed them; null until it has.
  final List<SessionSummary>? sessions;

  /// The sessions sheet's switch (decision AX), until the next sheet opens.
  final SessionSwitch? sessionSwitch;

  /// Each channel's log, keyed by channel id (decision BG).
  final Map<String, ChannelLog> channels;

  /// Each watched channel's canvas, as the host last sent it.
  final Map<String, WorkspaceCanvas> canvases;

  /// The host's number for each note and thought this phone asked for, by the
  /// `p<request>` the canvas drew it under first: it keeps its place.
  final Map<String, String> canvasNames;

  /// What waited on the phone while devbox was away and has since gone, until
  /// the next time.
  final SentBack? sentBack;

  /// Messages this phone posted that the board does not show yet, by request,
  /// oldest first: the [PendingPost]s in [mutations], the same map while they
  /// are the same.
  Map<int, PendingPost> get posts => mutations.derive(#posts, _postsOf, _samePosts);

  /// Goals this phone asked to close that the host has not answered, keyed by goal id.
  Map<String, GoalClose> get closes => {
        for (final close in mutations.of<GoalClose>())
          if (!close.acked) close.goal: close,
      };

  /// Each channel's settings as the host last sent them, keyed by channel id.
  final Map<String, ChannelRoles> channelRoles;

  /// The models the host last read, keyed by harness.
  final Map<String, HarnessModels> harnessModels;

  /// The channel setting on its way, or the one the host refused.
  RoleSet? get roleSet => mutations.of<RoleSet>().where((set) => !set.acked).lastOrNull;

  /// The settings read on its way, or the one the host could not answer.
  final SettingsRead? settingsRead;

  /// The workers a lead started that joined the fleet while it was known
  /// (decision BG), pane id to the moment each joined: their row takes decision
  /// AE's light once (see `joining` in `derive.dart`).
  final Map<String, DateTime> joined;

  /// Your messages to workers as their goals' leads hear of them (decision
  /// CN), by notice id, oldest first; read through `directNotices`.
  final Map<String, LeadNotice> notices;

  /// What this phone asked of the host that the host's state does not show
  /// yet. The rest of this state is only ever what the host said; the screens
  /// draw it with these replayed on top ([viewOf]).
  final Mutations mutations;

  /// The channel with [id], or null before the host sent it.
  ChannelLog? channelById(String id) => channels[id];

  /// The channel of [workspaceId], when the host runs a board there.
  ChannelSummary? channelOf(String workspaceId) => workspaceById(workspaceId)?.channel;

  /// Posts to [channel] the log does not show yet.
  List<PendingPost> pendingPosts(String channel) => [
        for (final post in posts.values)
          if (post.channel == channel) post,
      ];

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

  Workspace? workspaceById(String id) {
    for (final w in workspaces) {
      if (w.id == id) return w;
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
    bool? fleetKnown,
    List<Workspace>? workspaces,
    Map<String, Question>? questions,
    Map<String, List<Turn>>? turns,
    Set<String>? synced,
    Map<String, Working>? working,
    Map<String, Subagents>? subagents,
    Map<String, Processes>? processes,
    String? host,
    String? session,
    List<String>? mirrorArgv,
    bool? phoneSizing,
    bool? goalDoneNotes,
    List<Launcher>? launchers,
    Map<String, List<SlashCommand>>? commands,
    AgentStart? starting,
    bool clearStarting = false,
    StartFailure? startFailure,
    bool clearStartFailure = false,
    String? startedPane,
    bool clearStartedPane = false,
    WorkspaceClosure? workspaceClosure,
    bool clearWorkspaceClosure = false,
    Termination? termination,
    bool clearTermination = false,
    Creation? creation,
    bool clearCreation = false,
    WorktreeCreation? worktree,
    bool clearWorktree = false,
    String? refused,
    bool clearRefused = false,
    PushState? push,
    DateTime? lastSeenAt,
    List<SessionSummary>? sessions,
    SessionSwitch? sessionSwitch,
    bool clearSessionSwitch = false,
    Map<String, ChannelLog>? channels,
    Map<String, WorkspaceCanvas>? canvases,
    Map<String, String>? canvasNames,
    SentBack? sentBack,
    Map<String, ChannelRoles>? channelRoles,
    Map<String, HarnessModels>? harnessModels,
    SettingsRead? settingsRead,
    bool clearSettingsRead = false,
    Map<String, DateTime>? joined,
    Map<String, LeadNotice>? notices,
    Mutations? mutations,
  }) =>
      AppState(
        connection: connection ?? this.connection,
        nextTry: clearNextTry ? null : nextTry ?? this.nextTry,
        revision: revision ?? this.revision,
        fleetKnown: fleetKnown ?? this.fleetKnown,
        workspaces: workspaces ?? this.workspaces,
        questions: questions ?? this.questions,
        turns: turns ?? this.turns,
        synced: synced ?? this.synced,
        working: working ?? this.working,
        subagents: subagents ?? this.subagents,
        processes: processes ?? this.processes,
        host: host ?? this.host,
        session: session ?? this.session,
        mirrorArgv: mirrorArgv ?? this.mirrorArgv,
        phoneSizing: phoneSizing ?? this.phoneSizing,
        goalDoneNotes: goalDoneNotes ?? this.goalDoneNotes,
        launchers: launchers ?? this.launchers,
        commands: commands ?? this.commands,
        starting: clearStarting ? null : starting ?? this.starting,
        startFailure: clearStartFailure ? null : startFailure ?? this.startFailure,
        startedPane: clearStartedPane ? null : startedPane ?? this.startedPane,
        workspaceClosure: clearWorkspaceClosure ? null : workspaceClosure ?? this.workspaceClosure,
        termination: clearTermination ? null : termination ?? this.termination,
        creation: clearCreation ? null : creation ?? this.creation,
        worktree: clearWorktree ? null : worktree ?? this.worktree,
        refused: clearRefused ? null : refused ?? this.refused,
        push: push ?? this.push,
        lastSeenAt: lastSeenAt ?? this.lastSeenAt,
        sessions: sessions ?? this.sessions,
        sessionSwitch: clearSessionSwitch ? null : sessionSwitch ?? this.sessionSwitch,
        channels: channels ?? this.channels,
        canvases: canvases ?? this.canvases,
        canvasNames: canvasNames ?? this.canvasNames,
        sentBack: sentBack ?? this.sentBack,
        channelRoles: channelRoles ?? this.channelRoles,
        harnessModels: harnessModels ?? this.harnessModels,
        settingsRead: clearSettingsRead ? null : settingsRead ?? this.settingsRead,
        joined: joined ?? this.joined,
        notices: notices ?? this.notices,
        mutations: mutations ?? this.mutations,
      );
}

/// Notices of direct messages held, newest kept; the host replays fewer on
/// connect.
const _noticesKept = 500;

/// Opening another herdr session from the sessions sheet (decision AX).
sealed class SessionSwitch {
  const SessionSwitch(this.target);

  final String target;
}

/// The phone redialled asking for [target]; the next welcome says where it landed.
final class SwitchSent extends SessionSwitch {
  const SwitchSent(super.target);
}

/// The host served another session than [target]: it stopped meanwhile.
final class SwitchMissed extends SessionSwitch {
  const SwitchMissed(super.target);
}

/// What stays when the phone opens another herdr session: the connection, the
/// host's own lists and the sessions sheet; the session's panes, chats and menus go.
AppState _leftSession(AppState state) => AppState(
      connection: state.connection,
      nextTry: state.nextTry,
      host: state.host,
      session: state.session,
      launchers: state.launchers,
      commands: state.commands,
      sessions: state.sessions,
      sessionSwitch: state.sessionSwitch,
    );

/// Applies one event. Pure: same state and event, same result.
/// The mutations the host's state now shows leave the queue; a dropped link
/// asks each what it is now.
AppState reduce(AppState state, AppEvent event) {
  final next = switch (event) {
    ConnectionEvent() => _reduceConnection(state, event),
    ServerEvent() => _reduceMsg(state, event.msg),
  };
  if (identical(next, state) || next.mutations.isEmpty) return next;
  final dropped = event is ConnectionEvent && event.connection != Connection.live;
  final mutations = (dropped ? next.mutations.dropAll() : next.mutations).settle(next);
  return identical(mutations, next.mutations) ? next : next.copyWith(mutations: mutations);
}

/// The panes [after] gained that a lead started, by pane id, with the moment
/// they joined (decision BG): their row, drawer row and strip cell take
/// decision AE's light. A fleet that arrives on a connection the app did not
/// know yet is the session's snapshot, not a worker joining, so nothing lights
/// then — a reconnect included, since the host answers its Welcome with one.
AppState _noteJoins(AppState before, AppState after) {
  if (!before.fleetKnown) return after;
  final had = {for (final w in before.workspaces) for (final p in w.panes) p.id};
  final at = DateTime.now();
  final joined = {
    for (final w in after.workspaces)
      for (final p in w.panes)
        if (!had.contains(p.id) && p.member?.workerOf != null) p.id: at,
  };
  if (joined.isEmpty) return after;
  return after.copyWith(joined: {...after.joined, ...joined});
}

/// A start or terminate in flight dies with the connection that carried it:
/// the host cannot tell us any more, so the menu offers it again and says why.
AppState _reduceConnection(AppState state, ConnectionEvent event) {
  var next = state.copyWith(
    connection: event.connection,
    nextTry: event.nextTry,
    clearNextTry: event.nextTry == null,
  );
  if (event.connection == Connection.live) return next;
  // The host remembers no registration across connections: the next `Hello`
  // re-registers, whatever the last answer was.
  if (state.push is! PushUnregistered) next = next.copyWith(push: const PushUnregistered());
  final start = state.starting;
  if (start != null) {
    next = next.copyWith(
      clearStarting: true,
      startFailure: StartFailure(kind: start.kind, reason: 'the connection dropped'),
    );
  }
  if (state.creation is CreateSent) {
    next = next.copyWith(creation: const CreateRefused(reason: 'the connection dropped'));
  }
  final worktree = state.worktree;
  if (worktree is WorktreeSent) {
    next = next.copyWith(worktree: WorktreeRefused(workspace: worktree.workspace, reason: 'the connection dropped'));
  }
  final closure = state.workspaceClosure;
  if (closure is CloseWorkspaceSent) {
    next = next.copyWith(workspaceClosure: CloseWorkspaceRefused(
      workspace: closure.workspace, name: closure.name, reason: 'the connection dropped',
    ));
  }
  final termination = state.termination;
  if (termination is TerminateSent) {
    next = next.copyWith(
      termination: TerminateRefused(
        pane: termination.pane,
        name: termination.name,
        reason: 'the connection dropped',
      ),
    );
  }
  if (state.settingsRead case final read? when read.failure == null) {
    next = next.copyWith(clearSettingsRead: true);
  }
  return next;
}

AppState _reduceMsg(AppState state, ServerMsg msg) {
  switch (msg) {
    case ChannelSettingsMsg():
      return state.copyWith(
          clearSettingsRead: state.settingsRead?.channel == msg.channel,
          // The settings after a set's ack say what took: the set is done.
          mutations: state.mutations.where((m) => m is! RoleSet || !m.acked || m.channel != msg.channel),
          channelRoles: {
        ...state.channelRoles,
        msg.channel: ChannelRoles(lead: msg.lead, workers: msg.workers),
      });
    case ModelsMsg():
      return state.copyWith(harnessModels: {
        ...state.harnessModels,
        msg.harness: HarnessModels(models: msg.models, efforts: msg.efforts, failed: msg.failed),
      });
    case ChannelSettingsSetMsg():
      return _updateMutation<RoleSet>(state, msg.request, (set) => set.taken);
    case SetChannelSettingsFailedMsg():
      return _updateMutation<RoleSet>(state, msg.request, (set) => set.withDelivery(Delivery.failed, reason: msg.reason));
    case Welcome():
      final asked = state.sessionSwitch;
      final landed = switch (asked) {
        SwitchSent(:final target) when target != msg.session => SwitchMissed(target),
        _ => null,
      };
      // Another session's panes reuse the same ids, so nothing of the last one may carry over.
      final from = state.session.isNotEmpty && state.session != msg.session ? _leftSession(state) : state;
      // A new connection starts a new revision series; the Fleet that follows replaces all.
      return from.copyWith(
        sessionSwitch: landed,
        clearSessionSwitch: landed == null && asked is SwitchSent,
        host: msg.host,
        session: msg.session,
        mirrorArgv: msg.mirrorArgv,
        phoneSizing: msg.phoneSizing,
        goalDoneNotes: msg.goalDoneNotes,
        launchers: msg.launchers,
        revision: 0,
        fleetKnown: false,
        connection: Connection.live,
        clearNextTry: true,
        // The host knows nothing of this phone's watches until it resends them.
        synced: const {},
        working: const {},
        subagents: const {},
        processes: const {},
        // Anything sent before the drop may or may not have reached the host.
        mutations: from.mutations.map(
          (m) => switch (m) {
            PendingPrompt() when m.delivery == Delivery.sending => m.withDelivery(Delivery.checking),
            // Its channel's log, sent again, decides before it reads not sent.
            PendingPost(thread: null) when m.delivery == Delivery.unconfirmed => m.withDelivery(Delivery.checking),
            _ => m,
          },
        ),
      );
    case FleetMsg():
      if (msg.fleet.revision < state.revision) return state;
      return _noteJoins(
        state,
        state.copyWith(
          revision: msg.fleet.revision,
          fleetKnown: true,
          workspaces: msg.fleet.workspaces,
          lastSeenAt: DateTime.now(),
        ),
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
      return _noteJoins(state, state.copyWith(revision: msg.revision, workspaces: workspaces));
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
        mutations: state.mutations.where((m) => m is! PendingPrompt || m.pane != msg.pane),
        joined: {...state.joined}..remove(msg.pane),
        notices: {
          for (final MapEntry(:key, :value) in state.notices.entries)
            if (value.pane != msg.pane) key: value,
        },
        synced: {...state.synced}..remove(msg.pane),
        working: {...state.working}..remove(msg.pane),
        subagents: {...state.subagents}..remove(msg.pane),
        processes: {...state.processes}..remove(msg.pane),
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
      return state.copyWith(
        turns: {...state.turns, msg.pane: next},
        // After a reconnect, a prompt these turns don't show is no longer
        // "checking"; one they show leaves the queue as the reducer settles it.
        mutations: state.mutations.map((m) => m is PendingPrompt &&
                m.pane == msg.pane &&
                m.delivery == Delivery.checking &&
                !m.shownIn(next)
            ? m.withDelivery(Delivery.unconfirmed)
            : m),
        synced: {...state.synced, msg.pane},
      );
    case WorkingMsg():
      final busy = msg.busy;
      return state.copyWith(
        working: busy == null
            ? ({...state.working}..remove(msg.pane))
            : {...state.working, msg.pane: Working(busy: busy, readAt: DateTime.now())},
      );
    case SubagentsMsg():
      return state.copyWith(
        subagents: msg.subagents.live == 0
            ? ({...state.subagents}..remove(msg.pane))
            : {...state.subagents, msg.pane: msg.subagents},
        processes: msg.processes.live == 0
            ? ({...state.processes}..remove(msg.pane))
            : {...state.processes, msg.pane: msg.processes},
      );
    case RefusedMsg() when refusesNotes(msg.reason):
      return state.notesFailed<PendingNote>(msg.reason);
    case RefusedMsg() when refusesEdits(msg.reason):
      return state.notesFailed<NoteEdit>(msg.reason);
    case RefusedMsg():
      final read = state.settingsRead;
      final push = state.push;
      final start = state.starting;
      // Only a registration the host could not read says this host has no
      // notifications: a refusal about anything else leaves it in flight.
      final unsupported = push is PushRegistering && pushRefused(msg.reason) is PushUnsupported;
      final leadUnsupported = start != null && msg.reason.contains('start_lead');
      // The host refuses a stale answer, or a tell it cannot retry, with a bare
      // `Refused`: with one of a kind in flight, this is it, and what it hid
      // shows again.
      var mutations = state.mutations;
      for (final List<Mutation> sent in [mutations.of<AnswerSent>().toList(), mutations.of<TellSent>().toList()]) {
        if (sent.length == 1) mutations = mutations.drop(sent.single.id);
      }
      return state.copyWith(
        mutations: mutations,
        refused: msg.reason,
        clearStarting: leadUnsupported,
        startFailure: leadUnsupported ? StartFailure(kind: start.kind, reason: msg.reason) : null,
        settingsRead: read == null || read.failure != null ? null : SettingsRead(channel: read.channel, failure: msg.reason),
        push: unsupported ? const PushUnsupported() : null,
      );
    // The controller paces uploads on these; the screens only see the progress it records.
    case ReceivedMsg():
    case UploadFailedMsg():
    // Previews go to `mediaPreviews`, which redraws the rows that show them.
    case PreviewMsg():
    case PreviewFailedMsg():
    // The controller hands the envelope to the notification inbox.
    case PushMsg():
    // Only the controller knows which message a request was; it marks it.
    case SendFailedMsg():
      return state;
    case StartedMsg():
      // Only the answer to the start this phone asked for counts.
      if (state.starting?.request != msg.request) return state;
      return state.copyWith(
        clearStarting: true,
        clearStartFailure: true,
        startedPane: msg.pane,
      );
    case CommandsMsg():
      return state.copyWith(commands: {...state.commands, msg.harness.name: msg.commands});
    case SessionsMsg():
      return state.copyWith(sessions: msg.sessions);
    case LeadNoticeMsg(:final notice):
      final notices = {...state.notices, notice.id: notice};
      if (notices.length > _noticesKept) notices.remove(notices.keys.first);
      return state.copyWith(notices: notices);
    case StartFailedMsg():
      final start = state.starting;
      if (start == null || start.request != msg.request) return state;
      return state.copyWith(
        clearStarting: true,
        startFailure: StartFailure(kind: start.kind, reason: msg.reason),
      );
    case WorkspaceClosedMsg():
      final sent = state.workspaceClosure;
      if (sent is! CloseWorkspaceSent || sent.request != msg.request || sent.workspace != msg.workspace) return state;
      return state.copyWith(workspaceClosure: CloseWorkspaceDone(workspace: sent.workspace, name: sent.name));
    case CloseWorkspaceFailedMsg():
      final sent = state.workspaceClosure;
      if (sent is! CloseWorkspaceSent || sent.request != msg.request) return state;
      return state.copyWith(workspaceClosure: CloseWorkspaceRefused(workspace: sent.workspace, name: sent.name, reason: msg.reason));
    case TerminatedMsg():
      final sent = state.termination;
      if (sent is! TerminateSent || sent.request != msg.request) return state;
      return state.copyWith(termination: TerminateDone(pane: sent.pane, name: sent.name));
    case WorkspaceCreatedMsg():
      final sent = state.creation;
      if (sent is! CreateSent || sent.request != msg.request) return state;
      return state.copyWith(creation: CreateDone(workspace: msg.workspace));
    case CreateWorkspaceFailedMsg():
      final sent = state.creation;
      if (sent is! CreateSent || sent.request != msg.request) return state;
      return state.copyWith(creation: CreateRefused(reason: msg.reason));
    case WorktreeCreatedMsg():
      final sent = state.worktree;
      if (sent is! WorktreeSent || sent.request != msg.request) return state;
      return state.copyWith(worktree: WorktreeDone(
        workspace: sent.workspace,
        made: msg.workspace,
        start: sent.start,
        pane: msg.pane,
        startFailed: msg.startFailed,
      ));
    case CreateWorktreeFailedMsg():
      final sent = state.worktree;
      if (sent is! WorktreeSent || sent.request != msg.request) return state;
      return state.copyWith(worktree: WorktreeRefused(workspace: sent.workspace, reason: msg.reason));
    case TerminateFailedMsg():
      final sent = state.termination;
      if (sent is! TerminateSent || sent.request != msg.request) return state;
      return state.copyWith(
        termination: TerminateRefused(pane: sent.pane, name: sent.name, reason: msg.reason),
      );
    case ChannelMsg():
      // A batch replaces from its `from` on: 0 starts the log over, a later one
      // rewrites the task lines from there (decision BG).
      final log = state.channels[msg.channel] ?? const ChannelLog();
      final current = log.entries;
      final kept = msg.from >= current.length ? current : current.sublist(0, msg.from);
      final next = [...kept, ...msg.entries];
      return _goalsChecked(state, msg.channel).copyWith(
        channels: {
          ...state.channels,
          msg.channel: msg.from == 0
              ? slidLog(log, next, start: msg.start)
              : log.copyWith(entries: next, failure: () => null),
        },
      );
    case ChannelFailedMsg():
      final current = state.channels[msg.channel];
      return _goalsChecked(state, msg.channel).copyWith(channels: {
        ...state.channels,
        msg.channel: (current ?? const ChannelLog()).copyWith(failure: () => msg.reason),
      });
    case ChannelOlderMsg():
      final log = state.channels[msg.channel];
      // An answer for a page the log no longer starts at is stale.
      if (log == null || log.oldestId != msg.before) return state;
      return state.copyWith(channels: {
        ...state.channels,
        msg.channel: log.copyWith(
          older: [...msg.entries, ...log.older],
          start: msg.start,
          olderFailure: () => null,
        ),
      });
    case ChannelOlderFailedMsg():
      final log = state.channels[msg.channel];
      if (log == null || log.oldestId != msg.before) return state;
      return state.copyWith(channels: {
        ...state.channels,
        msg.channel: log.copyWith(olderFailure: () => msg.reason),
      });
    case PostedMsg():
      final taken = _updateMutation<ThoughtReply>(state, msg.request, (reply) => reply.acked(msg.id));
      final post = state.mutations[msg.request];
      final named = post is PendingPost && post.thread == null
          ? taken.copyWith(canvasNames: {...taken.canvasNames, post.goalName: msg.id})
          : taken;
      return _updatePost(named, msg.request, (post) => post.posted(msg.id));
    case PostFailedMsg():
      final refused = _updateMutation<ThoughtReply>(state, msg.request, (reply) => reply.withDelivery(Delivery.failed, reason: msg.reason));
      return _updatePost(refused, msg.request, (post) => post.failed(msg.reason));
    case ResumedMsg():
      return _updateMutation<HoldResume>(state, msg.request, (resume) => resume.taken);
    case ResumeFailedMsg():
      return _updateMutation<HoldResume>(state, msg.request, (resume) => resume.withDelivery(Delivery.failed, reason: msg.reason));
    case GoalClosedMsg():
      return _updateMutation<GoalClose>(state, msg.request, (close) => close.taken);
    case CloseGoalFailedMsg():
      return _updateMutation<GoalClose>(state, msg.request, (close) => close.withDelivery(Delivery.failed, reason: msg.reason));
    case CanvasMsg():
      return state.copyWith(canvases: {...state.canvases, msg.channel: msg.canvas});
    case CanvasActedMsg():
      final asked = state.mutations[msg.request];
      // An edited note keeps its name: only what is new gets one.
      final made = asked is NoteAdd || asked is ThinkAsking;
      final named = msg.id != null && made
          ? state.copyWith(canvasNames: {...state.canvasNames, 'p${msg.request}': msg.id!})
          : state;
      return _updateMutation<CanvasMutation>(named, msg.request, (asked) => asked.acked(msg.id));
    case CanvasActFailedMsg():
      return _updateMutation<CanvasMutation>(state, msg.request, (asked) => asked.withDelivery(Delivery.failed, reason: msg.reason));
    case PushRegisteredMsg():
      final push = state.push;
      if (push is! PushRegistering || push.request != msg.request) return state;
      return state.copyWith(push: const PushRegistered());
    case PushFailedMsg():
      final push = state.push;
      if (push is! PushRegistering || push.request != msg.request) return state;
      return state.copyWith(push: pushRefused(msg.reason));
  }
}

/// The goal posts of [channel] that waited on its log: it has spoken, and what
/// it does not show is not confirmed.
AppState _goalsChecked(AppState state, String channel) {
  final mutations = state.mutations.map(
    (m) => m is PendingPost && m.channel == channel && m.thread == null && m.delivery == Delivery.checking
        ? m.withDelivery(Delivery.unconfirmed)
        : m,
  );
  return identical(mutations, state.mutations) ? state : state.copyWith(mutations: mutations);
}

/// The [T] this phone sent as [request], rewritten by [change]; [state] when
/// there is none: another request's answer, or one already done.
AppState _updateMutation<T extends Mutation>(AppState state, int request, Mutation Function(T) change) {
  final mutations = state.mutations.update(request, (m) => m is T ? change(m) : m);
  return identical(mutations, state.mutations) ? state : state.copyWith(mutations: mutations);
}

/// Records a post that left the phone, so the channel shows it at once.
AppState postSent(AppState state, PendingPost post) =>
    state.copyWith(mutations: state.mutations.add(post));

/// [request]'s post rewritten by [change]; [state] when it is not on its way.
AppState updatePost(AppState state, int request, PendingPost Function(PendingPost) change) =>
    _updatePost(state, request, change);

AppState _updatePost(AppState state, int request, PendingPost Function(PendingPost) change) {
  final mutations = state.mutations.update(request, (m) => m is PendingPost ? change(m) : m);
  return identical(mutations, state.mutations) ? state : state.copyWith(mutations: mutations);
}

/// The board has not answered [request] in time: it may never have arrived,
/// so it reads unconfirmed, with its resend. [state] when it was answered.
AppState postUnanswered(AppState state, int request) => _updatePost(
      state,
      request,
      (post) => post.delivery == Delivery.sending && !post.acked ? post.withDelivery(Delivery.unconfirmed) : post,
    );

/// [request]'s post gone: retried as a new one, deleted from this phone
/// (decision CF), or done. An answer the board gives it later finds nothing to
/// change, and the log shows whatever it did take.
AppState dropPost(AppState state, int request) {
  final mutations = state.mutations.drop(request);
  return identical(mutations, state.mutations) ? state : state.copyWith(mutations: mutations);
}

/// Records a channel setting on its way, until the host answers.
/// It replaces any earlier set's note: one setting at a time, as the menu shows.
AppState roleSetSent(AppState state, RoleSet set) =>
    state.copyWith(mutations: state.mutations.where((m) => m is! RoleSet || m.acked).add(set));

/// Asking for [channel]'s settings forgets an earlier refusal, so opening the
/// level again is a retry.
AppState settingsReadSent(AppState state, String channel) => state.copyWith(settingsRead: SettingsRead(channel: channel));

/// Records a goal being closed, until the host answers.
AppState closeGoalSent(AppState state, GoalClose close) => state.copyWith(
    mutations: state.mutations.where((m) => m is! GoalClose || m.acked || m.goal != close.goal).add(close));

/// Forgets why [goal] was not closed, as its head folds.
AppState goalCloseCleared(AppState state, String goal) {
  final close = state.closes[goal];
  if (close == null || close.failure == null) return state;
  return state.copyWith(mutations: state.mutations.drop(close.id));
}

/// Records a hold being lifted: it reads answered until the host says otherwise.
AppState resumeSent(AppState state, HoldResume resume) => state.copyWith(
    mutations: state.mutations.where((m) => m is! HoldResume || m.acked || m.channel != resume.channel).add(resume));

/// The host's answer to a registration, read for whether asking again could
/// help: a host with no notifier says so, and one too old to read the message
/// answers `unreadable message: <why>`.
PushState pushRefused(String reason) => switch (reason) {
      'refused' || 'this host does not send notifications yet' => const PushUnsupported(),
      _ when reason.startsWith('unreadable message') => const PushUnsupported(),
      _ => PushFailed(reason),
    };

/// Your messages in [pane] that reached the agent between [before] and [now]:
/// a prompt from this phone that left the pending list, or a message the
/// harness held (queued) that it has now taken. The zen view inks them as they land.
List<({YouTurn turn, bool wasQueued})> justDelivered(AppState before, AppState now, String pane) {
  final pendingNow = now.pending[pane] ?? const <PendingPrompt>[];
  final turnsBefore = before.turns[pane] ?? const <Turn>[];
  final left = [
    for (final p in before.pending[pane] ?? const <PendingPrompt>[])
      if (p.delivery != Delivery.failed && !pendingNow.any(p.sameAs)) p,
  ];
  final held = [
    for (final t in turnsBefore)
      if (t is YouTurn && t.queued) t,
  ];
  if (left.isEmpty && held.isEmpty) return const [];
  final had = {
    for (final t in turnsBefore)
      if (t is YouTurn && !t.queued) youKey(t),
  };
  return [
    for (final t in now.turns[pane] ?? const <Turn>[])
      if (t is YouTurn && !t.queued && !had.contains(youKey(t)))
        if (left.any((p) => p.shownIn([t])))
          (turn: t, wasQueued: false)
        // Whole, or a message typed elsewhere that starts like a held "yes" would ink.
        else if (held.any((q) => PendingPrompt.heldAs(t.text, q, whole: true)))
          (turn: t, wasQueued: true),
  ];
}

/// One of your messages across updates; the host resends the same turns.
String youKey(YouTurn turn) => '${turn.at}·${turn.text}';

/// Records a prompt that left the phone, so the conversation shows it at once.
/// A slash command is not one: Hermes runs it without storing a user row
/// (`/clear` starts a new session), so it would wait as "sending" forever.
/// [id] is the request the host echoes in a `send_failed`; a caller with no
/// counter of its own gets one no pending mutation holds.
AppState promptSent(AppState state, String paneId, String text, int at, {List<Attachment> media = const [], int? id}) {
  if (media.isEmpty && text.trimLeft().startsWith('/')) return state;
  final prompt = PendingPrompt(id: id ?? state.mutations.nextFree, pane: paneId, text: text, at: at, media: media);
  return state.copyWith(mutations: state.mutations.add(prompt));
}

/// The prompts in [mutations] by pane, oldest first.
Map<String, List<PendingPrompt>> _pendingOf(Mutations mutations) {
  final byPane = <String, List<PendingPrompt>>{};
  for (final prompt in mutations.of<PendingPrompt>()) {
    (byPane[prompt.pane] ??= []).add(prompt);
  }
  return byPane.isEmpty ? const {} : byPane;
}

/// [now], with each pane's list from [before] where it holds the same prompts.
Map<String, List<PendingPrompt>> _samePending(Map<String, List<PendingPrompt>> before, Map<String, List<PendingPrompt>> now) {
  final kept = {
    for (final MapEntry(:key, :value) in now.entries)
      key: switch (before[key]) {
        final was? when _sameItems(was, value) => was,
        _ => value,
      },
  };
  final same = kept.length == before.length && kept.entries.every((e) => identical(before[e.key], e.value));
  return same ? before : kept;
}

/// The posts in [mutations] by request, oldest first.
Map<int, PendingPost> _postsOf(Mutations mutations) {
  final posts = {for (final post in mutations.of<PendingPost>()) post.request: post};
  return posts.isEmpty ? const {} : posts;
}

Map<int, PendingPost> _samePosts(Map<int, PendingPost> before, Map<int, PendingPost> now) =>
    now.length == before.length && now.entries.every((e) => identical(before[e.key], e.value)) ? before : now;

bool _sameItems<T>(List<T> a, List<T> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (!identical(a[i], b[i])) return false;
  }
  return true;
}

/// Rewrites the pending prompt [id].
AppState updatePending(AppState state, int id, PendingPrompt Function(PendingPrompt) change) {
  final mutations = state.mutations.update(id, (m) => m is PendingPrompt ? change(m) : m);
  return identical(mutations, state.mutations) ? state : state.copyWith(mutations: mutations);
}

/// Panes whose harness has a host adapter have turns; the host sends none for
/// shells or any other harness.
bool hasTurns(AppState state, String paneId) => switch (state.paneById(paneId)?.agent?.harness) {
      HermesHarness() || ClaudeHarness() || CodexHarness() || AntigravityHarness() => true,
      OtherHarness() || null => false,
    };

/// Watched, able to have turns, and none arrived since they were asked for.
bool isSyncing(AppState state, String paneId) =>
    state.connection == Connection.live &&
    hasTurns(state, paneId) &&
    !state.synced.contains(paneId);

/// The pane's turns were asked for again: until they arrive it is syncing.
AppState syncing(AppState state, String paneId) {
  if (!state.synced.contains(paneId)) return state;
  return state.copyWith(synced: {...state.synced}..remove(paneId));
}

/// The host could not hand the prompt it knows as [request] to the agent.
AppState sendFailed(AppState state, int request, String reason) =>
    updatePending(state, request, (p) => p.failed(reason));

/// Forgets one pending prompt: before sending it again, or deleted from this
/// phone (decision CF). An answer the host gives it later finds nothing to
/// change, and the turns show whatever it did take.
AppState dropPending(AppState state, PendingPrompt prompt) {
  final mutations = state.mutations.drop(prompt.id);
  return identical(mutations, state.mutations) ? state : state.copyWith(mutations: mutations);
}

/// The answer to send for a pane, carrying the episode its question belongs to.
/// Null when the pane is not blocked any more, so a stale tap sends nothing.
AnswerMsg? answerMessage(AppState state, String paneId, Answer answer) {
  final question = state.questionFor(paneId);
  if (question == null) return null;
  return AnswerMsg(pane: paneId, episode: question.episode, answer: answer);
}

/// Clears the done check at once, so Home does not wait for the echo: an
/// [Opened] drawn over the fleet, never written into it.
AppState markOpened(AppState state, String paneId, {int? id}) {
  final pane = state.paneById(paneId);
  final agent = pane?.agent;
  if (pane == null || agent == null || pane.seen) return state;
  final opened = Opened(id: id ?? state.mutations.nextFree, pane: paneId, completionSeq: agent.completionSeq);
  return state.copyWith(mutations: state.mutations.add(opened));
}

/// Records an answer that left the phone: its question goes at once.
AppState answerSent(AppState state, AnswerMsg answer, {int? id}) => state.copyWith(
    mutations: state.mutations.add(AnswerSent(id: id ?? state.mutations.nextFree, pane: answer.pane, episode: answer.episode)));

/// Records a stop that left the phone: the agent reads not working at once.
AppState stopSent(AppState state, String pane, {int? id}) =>
    state.copyWith(mutations: state.mutations.add(StopSent(id: id ?? state.mutations.nextFree, pane: pane)));

/// Records a tell-again that left the phone: its failed line goes at once.
AppState tellSent(AppState state, String notice, {int? id}) =>
    state.copyWith(mutations: state.mutations.add(TellSent(id: id ?? state.mutations.nextFree, notice: notice)));

/// The controller's patience with [id] ran out and the host never showed it:
/// it is dropped, and the screens read as the host has it again.
AppState patienceLapsed(AppState state, int id) {
  final mutations = state.mutations.drop(id);
  return identical(mutations, state.mutations) ? state : state.copyWith(mutations: mutations);
}

/// Starting an agent needs the link: the host starts it, not the phone.
bool canStart(AppState state) =>
    state.connection == Connection.live && state.starting == null;

/// Records a start that left the phone, so the menu can say `starting …`.
AppState startRequested(AppState state, AgentStart start) =>
    state.copyWith(starting: start, clearStartFailure: true);

/// A start that failed without the host answering: the menu offers `start` again.
AppState startFailed(AppState state, String kind, String reason) => state.copyWith(
      clearStarting: true,
      startFailure: StartFailure(kind: kind, reason: reason),
    );

/// Drops what a previous menu left behind: its failure, and the pane it opened.
AppState startNotesCleared(AppState state) {
  if (state.startFailure == null && state.startedPane == null) return state;
  return state.copyWith(clearStartFailure: true, clearStartedPane: true);
}

/// Terminating needs the link, and one at a time.
bool canTerminate(AppState state) =>
    state.connection == Connection.live && state.termination is! TerminateSent;

/// Creating a workspace needs the link, and one at a time.
bool canCreateWorkspace(AppState state) =>
    state.connection == Connection.live && state.creation is! CreateSent;

/// Branching a worktree needs the link, and one at a time.
bool canCreateWorktree(AppState state) =>
    state.connection == Connection.live && state.worktree is! WorktreeSent;

/// [log] with a newest page [next] that replaces its [ChannelLog.entries]
/// (decision BN). The newest window slides as the channel grows: what fell
/// out of it joins the older pages rather than vanishing. A window that no
/// longer meets what was held (the phone was away for more than a page)
/// leaves a gap, so the older pages go and are read again.
ChannelLog slidLog(ChannelLog log, List<ChannelEntry> next, {required bool start}) {
  String? idOf(ChannelEntry entry) => switch (entry) {
        ChannelMessage(:final id) => id,
        ChannelTask(:final id) => id,
        ChannelGoal(:final id) => id,
        ChannelHost() || ChannelUnknown() => null,
      };
  final nextIds = {for (final entry in next) ?idOf(entry)};
  final current = log.entries;
  final meets = current.isEmpty || current.any((entry) => nextIds.contains(idOf(entry)));
  if (!meets) return ChannelLog(entries: next, start: start);
  final fell = <ChannelEntry>[];
  for (final entry in current) {
    final id = idOf(entry);
    if (id == null) continue;
    if (nextIds.contains(id)) break;
    fell.add(entry);
  }
  final older = [...log.older, ...fell];
  return ChannelLog(
    entries: next,
    older: older,
    start: start || log.start,
    olderFailure: log.olderFailure,
  );
}

/// [channel]'s older page is asked for again: its failure line goes.
AppState olderRetried(AppState state, String channel) {
  final log = state.channels[channel];
  if (log == null) return state;
  return state.copyWith(channels: {...state.channels, channel: log.copyWith(olderFailure: () => null)});
}
