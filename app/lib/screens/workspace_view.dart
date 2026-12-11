/// A workspace as a canvas (goal #8283; Open Design `specs/canvas-handoff.md`):
/// one surface you pan and pinch and its head, where a goal starts from the
/// notes gathered on it. A workspace with no lead yet and nothing on it lists
/// its agents by name instead (decision CN), over the same foot, so its first
/// goal starts from a note too.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../design/layout.dart';
import '../design/motion.dart';
import '../design/pane.dart';
import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/attach_files.dart';
import '../state/attention.dart';
import '../state/canvas_acts.dart';
import '../state/canvas_aside.dart';
import '../state/canvas_camera.dart';
import '../state/canvas_model.dart';
import '../state/derive.dart';
import '../state/goal_terms.dart';
import '../state/media.dart';
import '../state/term_dials.dart';
import '../state/workspace_goals.dart';
import '../voice/voice_input.dart';
import 'agent_peek_of.dart';
import 'attach_menu.dart' show pickPhoneFiles;
import 'box_attach.dart';
import 'canvas/attention_dock.dart';
import 'canvas/canvas_controller.dart';
import 'canvas/canvas_brought.dart';
import 'canvas/canvas_desk.dart';
import 'canvas/canvas_foot.dart';
import 'canvas/canvas_over.dart';
import 'canvas/canvas_head.dart';
import 'canvas/canvas_sheets.dart';
import 'canvas/dock_panel.dart';
import 'canvas/canvas_surface.dart';
import 'canvas/goal_beside.dart' show BesideBack;
import 'canvas/new_goal_sheet.dart';
import 'canvas/steer_sheet.dart';
import 'composer.dart';
import 'connection_line.dart';
import 'conversation.dart';
import '../design/focus_ring.dart';
import 'fold_slot.dart';
import 'frame_safe.dart';
import 'insets.dart';
import 'menu_parts.dart' show BlurIn, MenuNote;
import 'strip_tile.dart';
import 'surface.dart';

/// Sends [text] to [channel] as a new goal; false keeps the draft.
typedef GoalPost = bool Function(
  String channel,
  String text, {
  List<String> mentions,
  GoalTerms? terms,

  /// The canvas notes the goal was gathered from. The host puts what they
  /// carry on the goal.
  List<String> notes,
});

class WorkspaceScreen extends StatefulWidget {
  const WorkspaceScreen({
    required this.state,
    required this.workspaceId,
    required this.onBack,
    required this.onOpenGoal,
    required this.onDecide,
    required this.onCorrect,
    required this.onOpenAgent,
    required this.onCanvasAgent,
    required this.onTerminate,
    required this.onOpenTerminal,
    required this.onWatch,
    required this.onUnwatch,
    required this.onPost,
    required this.onRetryPost,
    required this.onDeletePost,
    required this.onRetry,
    this.onSettings,
    this.openLink = openInBrowser,
    this.memory,
    this.asks,
    this.shareNotes,
    this.teach = false,
    this.onTaught,
    this.terms,
    this.onTerms,
    this.pickMedia = sheetMedia,
    this.pickFiles = pickPhoneFiles,
    this.voice,
    this.onVoiceSettings,
    this.readAt,
    this.onRead,
    this.onReadOlder,
    this.onRetryOlder,
    this.onStartLead,
    this.onOpenStarted,
    this.onClearStartNotes,
    this.showBack = true,
    super.key,
  });

  final AppState state;
  final String workspaceId;
  final VoidCallback onBack;

  /// False on the desk, where the rail is Home (decision CQ).
  final bool showBack;

  /// A goal's head: its number, without `#`.
  final ValueChanged<String> onOpenGoal;

  /// What the dock's cards decide: sent, or held until devbox is back. False
  /// when it did neither.
  final bool Function(Decision decision) onDecide;

  /// A review's pull request.
  final Future<void> Function(Uri url) openLink;

  /// A correction for one task, posted into its goal; false keeps the draft.
  final bool Function(String channel, String goal, String text) onCorrect;

  /// The channel's settings (decision BU).
  final VoidCallback? onSettings;

  /// Starts a 1-on-1 session with the workspace's configured lead; returns the
  /// request id when sent, or null when it could not go.
  final int? Function()? onStartLead;

  /// Opens the newly started pane's session once the host answers `started`.
  final ValueChanged<String>? onOpenStarted;

  /// Clears a start failure shown on the canvas once dismissed.
  final VoidCallback? onClearStartNotes;

  /// Where the canvas was left, kept by the app between visits.
  final CanvasMemory? memory;

  /// What the canvas asks of the host for a channel's notes and goals.
  final CanvasAsks Function(String channel)? asks;

  /// A line about something shared into the app, said under the canvas once.
  final ValueNotifier<String?>? shareNotes;

  /// Whether this phone has yet to be taught the canvas's gestures, and what
  /// to call once it has been.
  final bool teach;
  final VoidCallback? onTaught;

  /// A tap on a row of the agents listed where there is no canvas yet: its
  /// peek (decision CJ).
  final ValueChanged<Pane> onOpenAgent;

  /// A tap on an agent's tile on the canvas, and its terminate (decision CR).
  final ValueChanged<Pane> onCanvasAgent;
  final void Function(String pane, String name) onTerminate;

  /// A prompt only the terminal answers (decision Y).
  final ValueChanged<Pane> onOpenTerminal;

  /// The host streams a channel's log only while it is watched.
  final ValueChanged<String> onWatch;
  final ValueChanged<String> onUnwatch;

  final GoalPost onPost;
  final void Function(PendingPost) onRetryPost;
  final void Function(PendingPost) onDeletePost;
  final VoidCallback onRetry;

  /// The terms the last goal sent to a channel carried (decision CL).
  final TermsChoice? Function(String channel)? terms;
  final void Function(String channel, TermsChoice choice)? onTerms;

  final Future<List<Attachment>?> Function(BuildContext context, List<Attachment> attached) pickMedia;
  final Future<List<PickedFile>?> Function() pickFiles;
  final VoiceInput? voice;
  final VoidCallback? onVoiceSettings;

  /// When a channel, or one goal in it, was last read (decision BK).
  final DateTime? Function(String channel, String? goal)? readAt;
  final void Function(String channel, DateTime at)? onRead;

  final ValueChanged<String>? onReadOlder;
  final ValueChanged<String>? onRetryOlder;

  @override
  State<WorkspaceScreen> createState() => _WorkspaceScreenState();
}

/// What the canvas's notes are read from, beside the fleet and the log.
typedef _Noted = ({WorkspaceCanvas? canvas, List<CanvasMutation> queue, Map<int, PendingPost> posts, Connection connection});

/// How long the foot says how a return from offline went.
const backSaidFor = Duration(seconds: 6);

Future<void> openInBrowser(Uri url) async {
  await launchUrl(url, mode: LaunchMode.externalApplication);
}

/// The workspace read once per change of the fleet or the log, so typing and
/// the box's motion never read the log again (docs/workloop/PERFORMANCE.md).
final class _Read {
  _Read(AppState state, String workspaceId)
      : workspaces = state.workspaces,
        log = _logOf(state, workspaceId),
        held = _heldOf(state),
        board = state.channelOf(workspaceId) != null,
        _noted = _notesOf(state, workspaceId),
        model = workspaceModel(state, workspaceId) {
    canvas = canvasModel(state, workspaceId, model);
    aside = canvasAside(state, workspaceId, model);
  }

  final List<Workspace> workspaces;
  final ChannelLog? log;
  /// Answers that wait on the phone: the canvas says so where each was given.
  final List<Held> held;

  /// A board runs here: the workspace has a channel.
  final bool board;
  final WorkspaceModel model;
  late final CanvasModel canvas;
  late final CanvasAside aside;
  final _Noted _noted;

  static _Noted _notesOf(AppState state, String workspaceId) {
    final channel = state.channelOf(workspaceId)?.id;
    return (
      canvas: channel == null ? null : state.canvases[channel],
      queue: state.canvasQueue,
      posts: state.posts,
      connection: state.connection,
    );
  }

  static ChannelLog? _logOf(AppState state, String workspaceId) {
    final channel = state.channelOf(workspaceId)?.id;
    return channel == null ? null : state.channelById(channel);
  }

  static List<Held> _heldOf(AppState state) => state.mutations.of<Held>().toList();

  bool holds(AppState state, String workspaceId) =>
      identical(workspaces, state.workspaces) &&
      identical(log, _logOf(state, workspaceId)) &&
      _noted == _notesOf(state, workspaceId) &&
      listEquals(held, _heldOf(state));

  /// An open goal has tasks the pages read so far do not reach.
  bool get short {
    final log = this.log;
    return log != null && !log.start && canvas.goals.any((goal) => goal.source.tasks.length < goal.source.row.tasks);
  }
}

class _WorkspaceScreenState extends State<WorkspaceScreen> with TickerProviderStateMixin, FrameSafeState<WorkspaceScreen> {
  /// Where the keys go once a note lets go of them.
  final _here = FocusNode(debugLabel: 'workspace');
  late final CanvasController _canvas;
  late final _memory = widget.memory ?? CanvasMemory();
  late final CanvasDesk _desk;

  /// The foot moves between the list and the canvas as a note starts there; a
  /// finger holding its mic stays on it.

  /// The canvas as the open sheets read it.
  final _aside = ValueNotifier<CanvasAside>(const CanvasAside());

  /// The workspace as the open New goal sheet reads it.
  final _goalFacts = ValueNotifier<NewGoalFacts>(
      (workspace: '', hasLead: false, canStart: false, remembered: dialDefaults, carried: ''));

  late final _beat = ConnectionBeat(() {
    if (mounted) setState(() {});
  });

  /// What was new in a goal when it was last opened from here.
  final _opened = <String, DateTime>{};

  /// The dials turned since the last goal went.
  TermsChoice? _picked;

  /// The goal that just landed from here, while its light is on it.
  ({String goal, DateTime at})? _lit;

  /// The return from offline the foot has finished saying.
  int? _seenBack;
  Timer? _leftTimer;
  bool _wasListed = false;
  bool _taught = false;

  /// The brought-in panel is open.
  bool _bringing = false;
  Timer? _backTimer;

  /// The card the dock shows, by key.
  String? _card;

  /// What the dock offers after an answer.
  DockOffer? _offer;

  /// The queue as last read.
  Attention? _attention;

  AttentionMemory get _queue => _memory.attention;

  bool get _docked => _card != null || _offer != null;

  /// The channel whose log is watched.
  String? _watched;
  int? _leadRequest;
  bool _leadFailed = false;

  /// When the channel was read as this screen opened.
  DateTime? _left;

  _Read? _read;
  late final AppLifecycleListener _lifecycle;

  Workspace? get _workspace => widget.state.workspaceById(widget.workspaceId);
  String? get _channel => widget.state.channelOf(widget.workspaceId)?.id;

  ChannelLog? get _log {
    final channel = _channel;
    return channel == null ? null : widget.state.channelById(channel);
  }

  bool get _live => widget.state.connection == Connection.live;

  /// Why the host could not serve the log, until the next batch (decision BH).
  String? get _boardFailure => _log?.failure;

  /// A new goal has a board to go to, and devbox to take it.
  bool get _canStart => _live && _channel != null && _boardFailure == null;

  TermsChoice? get _stored {
    final channel = _channel;
    return channel == null ? null : widget.terms?.call(channel);
  }

  TermsChoice get _terms => _picked ?? rememberedDials(_stored);

  @override
  void initState() {
    super.initState();
    _canvas = CanvasController(this);
    _desk = CanvasDesk(
      vsync: this,
      controller: _canvas,
      places: _memory.places,
      asks: _asks,
      voice: () => widget.voice,
      reduceMotion: () => MediaQuery.disableAnimationsOf(context),
      onStall: _showStall,
      onMakeGoal: (words) => unawaited(_newGoal(words)),
      pick: (held) => pickCarried(context, held, media: widget.pickMedia, files: widget.pickFiles),
      front: () => ModalRoute.of(context)?.isCurrent ?? true,
    )..addListener(_deskChanged);
    _desk.dictation.addListener(_deskChanged);
    _seenBack = widget.state.sentBack?.seq;
    if (_queue.done) _sayLeft();
    _watch();
    widget.shareNotes?.addListener(_shareNoted);
    WidgetsBinding.instance.addPostFrameCallback((_) => _shareNoted());
    _lifecycle = AppLifecycleListener(
      onPause: () {
        if (ModalRoute.of(context)?.isCurrent ?? true) _markRead();
      },
    );
  }

  void _watch() {
    final channel = _channel;
    if (channel == _watched) return;
    if (_watched case final old?) widget.onUnwatch(old);
    _watched = channel;
    if (channel == null) return;
    _left = widget.readAt?.call(channel, null);
    widget.onWatch(channel);
  }

  /// The newest entry of the log, in the board's time.
  DateTime? _seenUntil() {
    final log = _log;
    if (log == null || log.held.isEmpty) return null;
    final at = log.held.map(ChannelLog.logTime).reduce(math.max);
    return DateTime.fromMillisecondsSinceEpoch(at * 1000);
  }

  void _markRead() {
    final channel = _watched;
    final seen = _seenUntil();
    if (channel != null && seen != null) widget.onRead?.call(channel, seen);
  }

  @override
  void didUpdateWidget(WorkspaceScreen old) {
    super.didUpdateWidget(old);
    _watch();
    _beat.note(old.state.connection, widget.state.connection);
    if (widget.state.sentBack case final back? when back.seq != old.state.sentBack?.seq) {
      _backTimer?.cancel();
      _backTimer = Timer(backSaidFor, () {
        if (mounted) setState(() => _seenBack = back.seq);
      });
    }
    final channel = _channel;
    if (_leadRequest != null) {
      final pane = widget.state.startedPane;
      if (pane != null && pane != old.state.startedPane) {
        _leadRequest = null;
        _leadFailed = false;
        _afterFrame(() => widget.onOpenStarted?.call(pane));
      } else if (widget.state.starting == null && pane == null) {
        _leadRequest = null;
        _leadFailed = widget.state.startFailure != null;
      }
    }
    if (channel == null || identical(old.state, widget.state)) return;
    final before = {for (final post in old.state.pendingPosts(channel)) post.request};
    for (final post in widget.state.pendingPosts(channel)) {
      if (post.thread == null && !before.contains(post.request)) _desk.begun(post.goalName, post.notes);
    }
  }

  /// A goal that was on its way and now stands as the board's lights once.
  void _landed(CanvasModel before, CanvasModel now) {
    for (final sent in before.starting) {
      final goal = now.goals.where((goal) => goal.born == sent.id || goal.id == sent.post.postedId).firstOrNull;
      if (goal != null) _lit = (goal: goal.id, at: DateTime.now());
    }
  }

  @override
  void dispose() {
    _markRead();
    widget.shareNotes?.removeListener(_shareNoted);
    if (_watched case final channel?) widget.onUnwatch(channel);
    _lifecycle.dispose();
    _beat.dispose();
    _backTimer?.cancel();
    _leftTimer?.cancel();
    _desk.dispose();
    _aside.dispose();
    _goalFacts.dispose();
    _here.dispose();
    _canvas.dispose();
    super.dispose();
  }

  void _shareNoted() {
    final line = widget.shareNotes?.value;
    if (!mounted || line == null) return;
    widget.shareNotes?.value = null;
    _desk.say(line);
  }

  void _deskChanged() => redraw();

  CanvasAsks? _asks() {
    final channel = _channel;
    return channel == null ? null : widget.asks?.call(channel);
  }

  /// The gathered notes' words, with the terms they would start a goal on.
  Future<void> _newGoal(String words) {
    final workspace = _workspace;
    final read = _read;
    if (workspace == null || read == null) return Future.value();
    _goalFacts.value = _factsOf(workspace, read.model);
    return showNewGoalSheet(
      context: context,
      facts: _goalFacts,
      text: words,
      picked: _picked,
      onPicked: (choice) => setState(() => _picked = choice),
      onStart: _startGathered,
    );
  }

  bool _startGathered(String words) {
    if (!mounted || !_canStart) return false;
    if (!_postGoal(words, notes: _desk.handedIds)) return false;
    _desk.clear();
    return true;
  }

  static bool _hasLead(WorkspaceModel model) =>
      model.leads.isNotEmpty || model.agents.any((pane) => pane.member?.lead ?? false);

  NewGoalFacts _factsOf(Workspace workspace, WorkspaceModel model) => (
        workspace: workspace.label,
        hasLead: _hasLead(model),
        canStart: _canStart,
        remembered: rememberedDials(_stored),
        carried: _desk.carried.join(' · '),
      );

  Future<void> _addToGoal() async {
    final home = await showPickSheet(context: context, homes: _desk.aside.homes, count: _desk.gathered.length);
    if (mounted && home != null) _desk.file(_desk.picked, home.id);
  }

  Future<void> _sort() async {
    _desk.offerSort(false);
    final notes = _desk.sortable;
    var asked = _asks()?.think(ThinkKind.sort, notes);
    if (asked == null) return;
    final choice = await showSortSheet(
      context: context,
      aside: _aside,
      notes: notes.length,
      name: (by) => authorName(widget.state, by),
      find: (now) {
        final named = widget.state.canvasNames[asked];
        return now.sorts.where((thought) => thought.id == asked || thought.id == named).firstOrNull;
      },
      onRetry: (thought) => asked = _asks()?.retryThought(thought.id, ThinkKind.sort, thought.notes),
    );
    if (!mounted || choice == null) return;
    final cards = [for (final id in choice.notes) ?_desk.aside.card(id)];
    switch (choice) {
      case AddBundle(:final goal):
        _desk.file(cards, goal);
      case GatherBundle():
        _desk
          ..clear()
          ..gather(choice.notes);
      case GoalFromBundle(:final title):
        _desk
          ..clear()
          ..gather(choice.notes)
          ..makeGoal(title: title);
    }
  }

  /// Something stands open over the canvas, for Back to close before it leaves.
  bool get _layered => _desk.typing != null || _desk.gathered.isNotEmpty || _docked || _bringing;

  /// Closes the topmost thing open over the canvas; false when nothing is.
  bool _stepOut() {
    if (_desk.typing != null) {
      _desk.commit();
    } else if (_desk.gathered.isNotEmpty) {
      _desk.clear();
    } else if (_docked) {
      _closeDock();
    } else if (_bringing) {
      _closeBrought();
    } else {
      return false;
    }
    return true;
  }

  Future<void> _shelf() => showShelfSheet(
        context: context,
        aside: _aside,
        onOpen: (goal) => _openGoal(goal.id),
        onReview: (goal) => _showReview(goal.id),
        onBringBack: (goal) {
          _asks()?.goalAct(goal.id, GoalAct.unpark);
          if (!_live) _desk.say('#${goal.id} brought back · sends when back');
        },
        onPutAway: (news) {
          for (final goal in news) {
            _asks()?.goalAct(goal.id, GoalAct.putAway);
          }
          _desk.say('${news.length} put away · ${_live ? 'the shelf keeps them' : 'sends when back'}');
        },
      );

  void _openGoal(String goal) {
    _closeDock();
    final seen = _seenUntil();
    if (seen != null) setState(() => _opened[goal] = seen);
    widget.onOpenGoal(goal);
  }

  int? _since(String goal) {
    final channel = _channel;
    final at = _opened[goal] ?? (channel == null ? null : widget.readAt?.call(channel, goal)) ?? _left;
    return at == null ? null : at.millisecondsSinceEpoch ~/ 1000;
  }

  bool _lights(String goal) {
    final lit = _lit;
    return lit != null && lit.goal == goal && DateTime.now().difference(lit.at) < aeLight;
  }

  /// Sends a new goal on the dials' terms, which are then the remembered ones;
  /// false when it never left the phone.
  bool _postGoal(String typed, {List<String> notes = const []}) {
    final workspace = _workspace;
    final channel = _channel;
    if (workspace == null || channel == null) return false;
    final posted = postedText(widget.state, typed, channelMentionRows(workspace));
    final terms = _terms;
    final sent = widget.onPost(
      channel,
      posted.text,
      mentions: posted.mentions,
      terms: terms.at(DateTime.now()),
      notes: notes,
    );
    if (!sent) return false;
    setState(() {
      _queue.done = false;
      _picked = null;
    });
    widget.onTerms?.call(channel, terms);
    return true;
  }

  int _unread(String goal) {
    final source = _read?.canvas.goal(goal)?.source;
    return source == null ? 0 : source.rowSince(_since(goal)).unread;
  }

  void _steer(CanvasGoal goal, CanvasTask task) {
    final channel = _channel;
    if (channel == null) return;
    _closeDock();
    unawaited(showSteerSheet(
      context: context,
      goal: goal,
      task: task,
      onSend: (text) => widget.onCorrect(channel, goal.id, text),
    ));
  }

  Attention _readQueue(CanvasModel canvas) => attentionOf(widget.state, _channel, canvas, _queue, since: _since);

  /// A card of what moved counts as been to once you leave it.
  void _leaveCard() {
    final key = _card;
    if (key == null) return;
    if (_attention?.byKey(key) case final MovedWaiting item) _queue.saw(item.goal.id, item.movedAt);
  }

  void _show(Waiting item) {
    // The notes let go of the foot: the card takes its place.
    _desk
      ..commit()
      ..clear();
    setState(() {
      _leaveCard();
      _bringing = false;
      _card = item.key;
      _offer = null;
      _queue.done = false;
    });
    _aim(item);
  }

  void _openBrought() {
    _desk.commit();
    _closeDock();
    setState(() => _bringing = true);
  }

  void _closeBrought() {
    if (_bringing) setState(() => _bringing = false);
  }

  void _openDock() {
    final next = _attention?.next(after: _card);
    if (next != null) _show(next);
  }

  void _closeDock({bool done = false}) {
    if (!_docked && !done) return;
    setState(() {
      _leaveCard();
      _card = null;
      _offer = null;
      if (done) _queue.done = true;
    });
    if (done) _sayLeft();
  }

  /// The camera goes to what the card is about, above the dock.
  void _aim(Waiting item) {
    final still = MediaQuery.disableAnimationsOf(context);
    switch (item) {
      case AskWaiting(ask: Ask(:final goal?, :final task)):
        final tasks = _read?.canvas.goal(goal)?.tasks ?? const <CanvasTask>[];
        final displayed = canvasRegionRows(tasks);
        final row = displayed.indexWhere((each) => switch (each) {
              CanvasTaskRow(task: final eachTask) => eachTask.id == task?.id,
              CanvasFoldRow(:final tasks) => tasks.any((eachTask) => eachTask.id == task?.id),
            });
        final isFold = row < 0 ? null : [for (final each in displayed) each is CanvasFoldRow];
        _canvas.reveal(goal, row: row < 0 ? null : row, isFold: isFold, down: row < 0 ? 0.14 : 0.22, still: still);
      case AskWaiting(ask: Ask(:final pane?)):
        _canvas.revealAgent(pane.id, down: 0.22, still: still);
      case StallWaiting(:final goal):
        _canvas.reveal(goal.id, down: 0.14, still: still);
      case MovedWaiting(:final goal):
        _canvas.zoomInto(goal.id, still: still);
      case AskWaiting() || ReviewWaiting():
        break;
    }
  }

  /// Opens the dock on the first card [test] picks; false where none does.
  bool _showWhere(bool Function(Waiting item) test) {
    final item = _attention?.walk.where(test).firstOrNull;
    if (item == null) return false;
    _show(item);
    return true;
  }

  /// A stalled goal's card; the goal itself once it waits on nothing.
  void _showStall(String goal) {
    if (!_showWhere((item) => item is StallWaiting && item.goal.id == goal)) _openGoal(goal);
  }

  void _showReview(String goal) {
    if (!_showWhere((item) => item is ReviewWaiting && item.standing.id == goal)) _openGoal(goal);
  }

  /// A task with a question on it opens the dock on that question.
  void _askOn(String goal, String task) {
    if (!_showWhere((item) => item is AskWaiting && item.ask.goal == goal && item.ask.task?.id == task)) {
      _openGoal(goal);
    }
  }

  void _act(Waiting item, DockAct act) {
    switch (act) {
      case LaterAct():
        _queue.putOff(item.key);
        _settle(item, 'later · it waits at the back of the queue');
      case OpenAct():
        _openFrom(item);
      case AnswerAct() || WidenAct() || ResumeAct() || SteerAct() || DoToGoal():
        final decided = _decision(item, act);
        if (decided == null || !widget.onDecide(decided.$1)) return;
        _settle(item, _live ? decided.$2 : '${decided.$3} · sends when back');
    }
  }

  /// What [act] on [item]'s card asks for, what the dock says once it went, and
  /// the verb of it while it waits for devbox.
  (Decision, String, String)? _decision(Waiting item, DockAct act) {
    final channel = _channel;
    switch (item) {
      case AskWaiting(:final ask):
        final task = ask.task;
        final carries = '${ask.agent} carries on';
        switch (ask.kind) {
          case LineAsk(:final listed):
            if (channel == null || task == null) return null;
            HardLineDecision to(HardLineAnswer answer, [String words = '']) => HardLineDecision(
                  channel: channel,
                  goal: ask.goal,
                  task: task.id,
                  answer: answer,
                  words: words,
                  asked: _asked(ask, listed),
                );
            return switch (act) {
              AnswerAct(answer: AllowAnswer()) => (to(HardLineAnswer.allowOnce), 'allowed · $carries', 'allowed'),
              AnswerAct(answer: DenyAnswer()) => (to(HardLineAnswer.deny), 'denied · ${ask.agent} is told', 'denied'),
              WidenAct() => (to(HardLineAnswer.widen), 'allowed · $carries', 'allowed'),
              SteerAct(:final words) => (to(HardLineAnswer.deny, words), 'steered · ${ask.agent} has your words', 'steered'),
              _ => null,
            };
          case HeldAsk(:final words):
            if (channel == null || task == null) return null;
            LiftDecision to([String? reply]) => LiftDecision(
                  channel: channel,
                  goal: ask.goal,
                  task: task.id,
                  words: reply,
                  asked: _asked(ask, words),
                );
            return switch (act) {
              ResumeAct() => (to(), 'resumed · $carries', 'resumed'),
              SteerAct(:final words) => (to(words), 'steered · ${ask.agent} has your words', 'steered'),
              _ => null,
            };
          case PromptAsk(:final question?):
            if (act case AnswerAct(:final answer)) {
              final said = switch (answer) {
                AllowAnswer() => ('allowed · $carries', 'allowed'),
                DenyAnswer() => ('denied · ${ask.agent} is told', 'denied'),
                PickAnswer() || ReplyAnswer() => ('answered · $carries', 'answered'),
              };
              return (PaneDecision(pane: question.pane, episode: question.episode, answer: answer), said.$1, said.$2);
            }
            return null;
          case PromptAsk():
            return null;
        }
      case StallWaiting(:final goal):
        if (channel == null || act is! DoToGoal) return null;
        final decision = GoalDecision(channel: channel, goal: goal.id, act: act.act);
        final lead = goal.leadName ?? 'its lead';
        return switch (act.act) {
          GoalAct.nudge => (decision, 'nudged · $lead picks up where it stopped', 'nudged'),
          GoalAct.restart => (decision, 'restarted · $lead reads the plan and goes on', 'restarted'),
          GoalAct.park => (decision, 'parked · #${goal.id} is on the shelf, nothing lost', 'parked'),
          GoalAct.unpark || GoalAct.reviewed || GoalAct.putAway => null,
        };
      case ReviewWaiting(:final standing, :final title):
        if (channel == null || act is! DoToGoal || act.act != GoalAct.reviewed) return null;
        final decision = GoalDecision(channel: channel, goal: standing.id, act: act.act);
        return standing.waits == Waits.read
            ? (decision, 'read · #${standing.id} $title is off your list', 'read')
            : (decision, 'reviewed · #${standing.id} $title moves to the shelf', 'reviewed');
      case MovedWaiting():
        return null;
    }
  }

  static AskedMark _asked(Ask ask, String words) => (words: words, at: ask.at);

  /// After an answer: what happened and what comes next, or the end of the queue.
  void _settle(Waiting item, String said) {
    if (_attention?.next(after: item.key) == null) {
      _closeDock(done: true);
      return;
    }
    setState(() {
      _card = null;
      _offer = DockOffer(said: said, after: item.key);
    });
  }

  void _openFrom(Waiting item) {
    switch (item) {
      case AskWaiting(ask: Ask(:final pane?)):
        _closeDock();
        widget.onOpenTerminal(pane);
      case ReviewWaiting(:final standing):
        final url = standing.waits == Waits.review ? Uri.tryParse(standing.pr?.url ?? '') : null;
        if (url != null && url.hasScheme) {
          unawaited(widget.openLink(url));
        } else if (standing.waits == Waits.read) {
          _openGoal(standing.id);
        }
      case AskWaiting() || StallWaiting() || MovedWaiting():
        break;
    }
  }

  /// What the dock shows now: its card as the queue has it, or the offer.
  DockView? _dockView(Attention attention) {
    if (_offer case final offer?) return offer;
    final key = _card;
    if (key == null) return null;
    final item = attention.byKey(key);
    if (item != null) return DockCard(item, attention.place(item));
    // Answered elsewhere, or no longer waiting: on to what is left.
    if (attention.next(after: key) != null) return DockOffer(after: key);
    _card = null;
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final workspace = _workspace;
    if (workspace == null) {
      return GoneScreen(label: '// workspace', text: 'This workspace is gone.', onBack: widget.onBack);
    }
    // Rebuilds as a screen over this one leaves, so its read marks show.
    ModalRoute.isCurrentOf(context);
    var read = _read;
    if (read == null || !read.holds(widget.state, widget.workspaceId)) {
      final before = read?.canvas;
      read = _read = _Read(widget.state, widget.workspaceId);
      if (before != null) _landed(before, read.canvas);
      _readBack(read);
      _desk.read(read.aside);
      _publish(read.aside);
    }
    final aside = read.aside;
    // Something brought in or shelved shows the canvas even before a lead does,
    // and so does a note being typed or said: it needs somewhere to stand.
    // While something is being said nothing changes places: the finger that
    // says it rests on the canvas, or on the mic under the list.
    final listed = _desk.listening != null
        ? _wasListed
        : !read.model.led &&
            !read.model.loading &&
            aside.loose.isEmpty &&
            aside.thoughts.isEmpty &&
            read.canvas.starting.isEmpty &&
            aside.tray.isEmpty &&
            aside.shelf.isEmpty &&
            _desk.typing == null;
    _wasListed = listed;
    // It closes once nothing waits.
    if (aside.tray.isEmpty) _bringing = false;
    if (!listed) _teach();
    final canvas = read.canvas;
    final attention = _readQueue(canvas);
    _publishFacts(workspace, read.model);
    final view = listed ? null : _dockView(attention);
    _attention = attention;
    final head = CanvasHead(
      where: '// ${widget.state.host} [ ${widget.state.session} ]',
      name: workspace.label,
      onBack: widget.onBack,
      showBack: widget.showBack,
      questions: attention.asks.length,
      waiting: attention.waiting,
      moved: attention.moved.length,
      said: attentionSaid(attention),
      onWaiting: listed ? null : _openDock,
      onFit: listed ? null : () => _canvas.fit(still: MediaQuery.disableAnimationsOf(context)),
      onSettings: _channel == null ? null : widget.onSettings,
    );
    final foot = _channel == null ? null : _foot(read, attention, listed: listed);
    // The canvas runs to the screen's edge unless the gathered bar is under it.
    final bottom = foot == null ? bottomGap(context) : AtSpace.space3;
    final top = listed ? const <Widget>[] : _topLines();
    final cornered = !aside.shelf.isEmpty || aside.tray.isNotEmpty;
    final surface = listed
        ? null
        : CanvasSurface(
            state: widget.state,
            model: canvas,
            aside: aside,
            desk: _desk,
            under: bottom - AtSpace.space3 + (cornered ? AtSizes.hit + AtSpace.space3 : 0),
            over: top.length * (AtSizes.hit + AtSpace.space2),
            logged: read.log != null,
            controller: _canvas,
            memory: _memory,
            closeDock: () {
              if (!_docked && !_bringing) return false;
              _closeDock();
              _closeBrought();
              return true;
            },
            unread: _unread,
            lit: _litNow(),
            onOpenGoal: _openGoal,
            onAsk: _askOn,
            onSteer: _steer,
            onOpenAgent: _openAgent,
            onTerminate: widget.onTerminate,
            onRetryPost: widget.onRetryPost,
            onDeletePost: widget.onDeletePost,
            onTwoFingerHold: widget.onStartLead == null ? null : _startLead,
          );
    final body = surface == null
        ? _back(_list(workspace, read))
        : Stack(
            fit: StackFit.expand,
            children: [surface, _over(read, attention, top: top, bottom: bottom)],
          );
    final column = AtColumn(
      child: SafeArea(
        bottom: false,
        child: listed
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [head, Expanded(child: body), ?foot],
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // The canvas takes every other swipe: it is a pan there.
                  _back(head, fill: false),
                  // The dock lies over the canvas and the foot, never the head.
                  Expanded(
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [Expanded(child: body), ?foot],
                        ),
                        AttentionDock(
                          state: widget.state,
                          attention: attention,
                          view: view,
                          onAct: _act,
                          onNext: _show,
                          onDone: () => _closeDock(done: true),
                          onDismiss: _closeDock,
                        ),
                        DockPanel(
                          label: 'Brought in',
                          onDismiss: _closeBrought,
                          child: _bringing ? BroughtList(items: aside.tray, desk: _desk, onClose: _closeBrought) : null,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
      ),
    );
    final open = _layered;
    BesideBack.maybeOf(context)?.canvasFirst = open;
    return PopScope(
      canPop: !open,
      onPopInvokedWithResult: (popped, _) {
        // Popped from under whatever is open: the words go with it.
        if (popped) {
          _desk.commit();
        } else {
          _stepOut();
        }
      },
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.escape): () {
            if (_desk.revert() || _stepOut()) {
              _here.requestFocus();
            } else {
              widget.onBack();
            }
          },
        },
        child: Focus(
          focusNode: _here,
          autofocus: true,
          child: ColoredBox(color: AtColors.bg, child: AtPaneSeat(child: column)),
        ),
      ),
    );
  }

  void _openAgent(Pane pane) {
    _closeDock();
    widget.onCanvasAgent(pane);
  }

  void _startLead() {
    if (widget.state.connection == Connection.offline) {
      _desk.say('${widget.state.host} is offline, so nothing can start');
      return;
    }
    if (widget.state.connection != Connection.live) {
      _desk.say('reconnecting to ${widget.state.host}');
      return;
    }
    if (widget.state.starting != null) return;
    _closeDock();
    _closeBrought();
    final request = widget.onStartLead?.call();
    if (request != null) {
      setState(() {
        _leadRequest = request;
        _leadFailed = false;
      });
    } else if (widget.state.startFailure != null) {
      setState(() => _leadFailed = true);
    }
  }

  /// A swipe right over [child] is Back (decision CH): it carries the level
  /// away, or closes one thing open over it. A table or code block that can
  /// still scroll back keeps its own. The zone sits over it, so its swipe is
  /// first in the arena; every other touch goes through.
  Widget _back(Widget child, {bool fill = true}) => Stack(
        fit: fill ? StackFit.expand : StackFit.passthrough,
        children: [
          child,
          Positioned.fill(
            child: SurfaceZone(
              dir: 1,
              begin: () => _layered ? _SwipeOut(_stepOut) : SurfaceHandle.of(context)?.swipeAway(),
              allow: (at) => !scrollsBack(at, viewId: View.of(context).viewId),
              child: const SizedBox.expand(),
            ),
          ),
        ],
      );

  /// A sheet that is open redraws after this frame.
  void _publish(CanvasAside aside) => _afterFrame(() => _aside.value = aside);

  void _publishFacts(Workspace workspace, WorkspaceModel model) {
    final facts = _factsOf(workspace, model);
    if (facts != _goalFacts.value) _afterFrame(() => _goalFacts.value = facts);
  }

  void _afterFrame(VoidCallback then) => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) then();
      });

  /// Reads older pages while an open goal's tasks lie before the oldest read.
  void _readBack(_Read read) {
    final channel = _channel;
    if (channel == null || !read.short) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onReadOlder?.call(channel);
    });
  }

  String? _litNow() {
    final lit = _lit;
    return lit != null && _lights(lit.goal) ? lit.goal : null;
  }

  Widget _list(Workspace workspace, _Read read) {
    final agents = read.model.agents;
    return ListView.builder(
      padding: EdgeInsets.zero,
      physics: const AlwaysScrollableScrollPhysics(),
      itemCount: agents.length + 2,
      itemBuilder: (context, i) {
        if (i == 0) return _section('agents', agents.length);
        if (i > agents.length) return _note(read.model.shells, board: read.board);
        final pane = agents[i - 1];
        return _AgentRow(
          key: ValueKey('agent ${pane.id}'),
          agent: tileAgent(widget.state, pane),
          tab: pane.tab,
          onTap: () => widget.onOpenAgent(pane),
        );
      },
    );
  }

  Widget _section(String word, int count) => Semantics(
        header: true,
        child: Container(
          padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, AtSpace.space4, AtSpace.edgeSheet, AtSpace.space2),
          decoration: BoxDecoration(border: Border(bottom: BorderSide(color: AtColors.line))),
          child: Lbl('// $word · $count'),
        ),
      );

  Widget _note(int shells, {required bool board}) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: AtSpace.edgeSheet, vertical: AtSpace.space4),
        child: Lbl(
          [
            '// $shells shell${shells == 1 ? '' : 's'}',
            if (board) '// no lead here yet. your first goal starts one.',
          ].join('\n'),
          maxLines: 4,
        ),
      );

  /// Under the canvas only the gathered notes. Under the agent list of a
  /// workspace with no lead, the lines and the way to start a note.
  Widget? _foot(_Read read, Attention attention, {required bool listed}) {
    // A note being typed has the keyboard.
    final acts = _desk.typing == null && widget.asks != null;
    if (!listed && !(acts && (_desk.gathered.isNotEmpty || _desk.selectedGoals.isNotEmpty))) return null;
    return Container(
      decoration: BoxDecoration(border: Border(top: BorderSide(color: AtColors.line))),
      padding: EdgeInsets.only(bottom: bottomGap(context)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (listed) ..._listLines(read, attention),
          if (acts)
            Padding(
              key: const ValueKey('canvas foot'),
              padding: const EdgeInsets.fromLTRB(AtSpace.edgeInput, AtSpace.space2, AtSpace.edgeInput, 0),
              child: listed
                  ? ListStart(
                      desk: _desk,
                      refusals: widget.state.canvasRefusals(_channel!),
                      onSettings: widget.onVoiceSettings,
                    )
                  : _desk.selectedGoals.isNotEmpty
                      ? GoalSelectFoot(desk: _desk, model: read.canvas)
                      : CanvasFoot(desk: _desk, onAddToGoal: () => unawaited(_addToGoal())),
            ),
        ],
      ),
    );
  }

  List<Widget> _listLines(_Read read, Attention attention) {
    final channel = _channel!;
    return [
      // Keyed, so a line coming or going above the box never rebuilds it.
      if (connectionLineFor(widget.state, _beat, widget.onRetry) case final line?)
        KeyedSubtree(key: const ValueKey('line'), child: line),
      FoldSlot(
        key: const ValueKey('board'),
        grow: false,
        row: switch (_boardFailure) {
          final reason? when !_beat.showing(widget.state.connection) => Padding(
              padding: const EdgeInsets.fromLTRB(AtSpace.edgeInput, 6, AtSpace.edgeInput, 0),
              child: BoardLine(reason: reason, onRetry: () => widget.onWatch(channel)),
            ),
          _ => null,
        },
      ),
      FoldSlot(
        key: const ValueKey('older'),
        grow: false,
        row: read.log?.olderFailure == null
            ? null
            : Padding(
                padding: const EdgeInsets.symmetric(horizontal: AtSpace.edgeInput),
                child: OlderFailedLine(onRetry: () => widget.onRetryOlder?.call(channel)),
              ),
      ),
      FoldSlot(
        key: const ValueKey('left'),
        grow: false,
        row: switch (_leftSaid(read, attention)) {
          final said? => Padding(
              padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, AtSpace.space2, AtSpace.edgeSheet, 0),
              child: _LeftLine(said),
            ),
          _ => null,
        },
      ),
    ];
  }

  /// The lines over the head of the canvas: the connection, then the board.
  List<Widget> _topLines() {
    final channel = _channel;
    if (channel == null) return const [];
    const inset = EdgeInsets.symmetric(horizontal: AtSpace.space3);
    return [
      // The line itself: a card has its own edges, not the foot's.
      if (_beat.showing(widget.state.connection))
        CanvasCard(
          key: const ValueKey('line'),
          // `Retry` stands on the card's right edge, as the design draws it.
          padding: const EdgeInsets.only(left: AtSpace.space3),
          child: ConnectionLine(connection: widget.state.connection, nextTry: widget.state.nextTry, onRetry: widget.onRetry),
        ),
      if (_boardFailure case final reason? when !_beat.showing(widget.state.connection))
        CanvasCard(
          key: const ValueKey('board'),
          padding: inset,
          child: BoardLine(reason: reason, onRetry: () => widget.onWatch(channel)),
        ),
      if (_read?.log?.olderFailure != null)
        CanvasCard(
          key: const ValueKey('older'),
          // The line stands 11px under what is over it, and here in the middle.
          padding: inset.copyWith(bottom: 11),
          child: OlderFailedLine(onRetry: () => widget.onRetryOlder?.call(channel)),
        ),
    ];
  }

  Widget _over(_Read read, Attention attention, {required List<Widget> top, required double bottom}) {
    final channel = _channel;
    final shelf = read.aside.shelf;
    return CanvasOver(
      desk: _desk,
      // A canvas that only shows asked for nothing that could be refused.
      refusals: channel == null || widget.asks == null ? const [] : widget.state.canvasRefusals(channel),
      onBrought: _openBrought,
      onSort: () => unawaited(_sort()),
      onSettings: widget.onVoiceSettings,
      bottom: bottom,
      top: top,
      shelf: shelf.isEmpty ? null : ShelfButton(shelf: shelf, onTap: () => unawaited(_shelf())),
      onStartLead: widget.onStartLead == null ? null : _startLead,
      said: [
        if (widget.state.starting?.workspace == widget.workspaceId)
          const CanvasCard(
            key: ValueKey('starting lead'),
            padding: EdgeInsets.all(AtSpace.space3),
            child: MenuNote('// starting …', ring: true),
          ),
        if (_leadFailed)
          if (widget.state.startFailure case final failure?)
            CanvasCard(
              key: const ValueKey('start lead failed'),
              padding: const EdgeInsets.all(AtSpace.space3),
              child: FocusRing(
                inside: true,
                onActivate: _dismissLeadFailure,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _dismissLeadFailure,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      MenuNote("// ${failure.kind} didn't start", alert: true),
                      const SizedBox(height: AtSpace.space2),
                      CodeTile(failure.reason),
                    ],
                  ),
                ),
              ),
            ),
        if (_desk.typing != null)
          if (_desk.leftOut case final note?)
            CanvasCard(
              key: const ValueKey('left out'),
              padding: const EdgeInsets.all(AtSpace.space3),
              child: BlurIn(key: ValueKey(note), child: FileNote(text: note)),
            ),
        if (channel != null)
          if (_leftSaid(read, attention) case final said?)
            CanvasCard(key: const ValueKey('left'), padding: const EdgeInsets.all(AtSpace.space3), child: _LeftLine(said)),
      ],
    );
  }

  void _dismissLeadFailure() {
    setState(() => _leadFailed = false);
    widget.onClearStartNotes?.call();
  }

  /// The first canvas a writer sees teaches its gestures, once.
  void _teach() {
    if (!widget.teach || _taught || widget.asks == null || _channel == null || _desk.typing != null) return;
    _taught = true;
    _afterFrame(() {
      if (_desk.line != null) return;
      _desk.say(_desk.teaching);
      widget.onTaught?.call();
    });
  }

  /// The line about what is left lasts as any other does.
  void _sayLeft() {
    _leftTimer?.cancel();
    _leftTimer = Timer(backSaidFor, () {
      if (mounted) setState(() => _leftTimer = null);
    });
  }

  /// What is left once you said you were done, and how what waited on the
  /// phone went when devbox came back.
  String? _leftSaid(_Read read, Attention attention) {
    final back = widget.state.sentBack;
    final returned = back != null && back.seq != _seenBack;
    return returned
        ? [
            'back online',
            if (back.sent > 0) '${back.sent} sent',
            if (back.stale > 0) '${back.stale} no longer asked',
          ].join(' · ')
        : _queue.done && !_docked && _leftTimer != null
            ? leftLine(widget.state, _channel, read.canvas, attention)
            : null;
  }
}

class _LeftLine extends StatelessWidget {
  const _LeftLine(this.said);

  final String said;

  @override
  Widget build(BuildContext context) =>
      Semantics(liveRegion: true, child: Lbl(said, color: AtColors.ink, maxLines: 2));
}

/// An agent by name, in a workspace with no lead yet (decision CN).
class _AgentRow extends StatelessWidget {
  const _AgentRow({required this.agent, required this.tab, required this.onTap, super.key});

  final TileAgent agent;
  final int tab;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final word = agent.status?.word ?? 'last seen';
    return Semantics(
      container: true,
      button: true,
      label: '${agent.name}, tab $tab, $word',
      onTap: onTap,
      excludeSemantics: true,
      child: FocusRing(
        onActivate: onTap,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: AtSizes.rowMin),
            padding: const EdgeInsets.symmetric(horizontal: AtSpace.edgeSheet, vertical: AtSpace.space2),
            decoration: BoxDecoration(border: Border(bottom: BorderSide(color: AtColors.line))),
            child: Row(
              children: [
                AgentSquare(agent, size: AtSizes.hit),
                const SizedBox(width: AtSpace.space3),
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(agent.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: AtText.ui),
                      const SizedBox(height: AtSpace.spaceHalf),
                      Lbl('tab $tab'),
                    ],
                  ),
                ),
                const SizedBox(width: AtSpace.space3),
                Lbl(word),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A swipe Back with something open over the level: the level stays where it
/// is, and landing closes the topmost thing.
class _SwipeOut implements SurfaceGesture {
  const _SwipeOut(this.out);

  final VoidCallback out;

  @override
  double get carried => 0;

  @override
  void update(double travel) {}

  @override
  void settle({required bool lands, required double velocity}) {
    if (lands) out();
  }

  @override
  void cancel() {}
}
