/// A workspace as a canvas (goal #8283; Open Design `specs/canvas-handoff.md`):
/// one surface you pan and pinch and its head, where a goal starts from the
/// notes gathered on it. A workspace with no lead yet lists its agents by name
/// instead (decision CN), over the box that sends its first goal with its terms
/// (decision CL).
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/rendering.dart' show CustomSemanticsAction;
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
import 'canvas/canvas_desk.dart';
import 'canvas/canvas_foot.dart';
import 'canvas/canvas_head.dart';
import 'canvas/canvas_sheets.dart';
import 'canvas/canvas_surface.dart';
import 'canvas/goal_beside.dart' show BesideBack;
import 'canvas/new_goal_sheet.dart';
import 'canvas/steer_sheet.dart';
import 'composer.dart';
import 'connection_line.dart';
import 'conversation.dart';
import 'focus_ring.dart';
import 'fold_slot.dart';
import 'insets.dart';
import 'mention_list.dart';
import 'menu_parts.dart' show BlurIn;
import 'pending_post.dart';
import 'receiver_line.dart';
import 'strip_tile.dart';
import 'surface.dart';
import 'term_dials.dart';

/// Sends [text] to [channel] as a new goal; false keeps the draft.
typedef GoalPost = bool Function(
  String channel,
  String text, {
  List<String> mentions,
  List<Attachment> media,
  GoalTerms? terms,

  /// The canvas notes the goal was gathered from.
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
    super.key,
  });

  final AppState state;
  final String workspaceId;
  final VoidCallback onBack;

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

  /// Where the canvas was left, kept by the app between visits.
  final CanvasMemory? memory;

  /// What the canvas asks of the host for a channel's notes and goals.
  final CanvasAsks Function(String channel)? asks;

  /// A line about something shared into the app, said under the canvas once.
  final ValueNotifier<String?>? shareNotes;

  /// An agent's tile or row: its peek (decision CJ).
  final ValueChanged<Pane> onOpenAgent;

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
/// the box's motion never read the log again (docs/PERFORMANCE.md).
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

class _WorkspaceScreenState extends State<WorkspaceScreen> with TickerProviderStateMixin, BoxAttach<WorkspaceScreen> {
  final _composer = TextEditingController();
  final _focus = FocusNode();

  /// Where the keys go once a note lets go of them.
  final _here = FocusNode(debugLabel: 'workspace');
  late final CanvasController _canvas;
  late final _memory = widget.memory ?? CanvasMemory();
  final _dials = GlobalKey<TermDialsState>();
  late final CanvasDesk _desk;

  /// The canvas as the open sheets read it.
  final _aside = ValueNotifier<CanvasAside>(const CanvasAside());

  /// The workspace as the open New goal sheet reads it.
  final _goalFacts = ValueNotifier<NewGoalFacts>((workspace: '', hasLead: false, canStart: false, remembered: dialDefaults));

  late final _dictation = Dictation(
    vsync: this,
    voice: () => widget.voice,
    controller: _composer,
    boxFocus: _focus,
    reduceMotion: () => MediaQuery.disableAnimationsOf(context),
    canListen: () => _live,
  )..addListener(_repaint);

  late final _mentions = MentionBox(controller: _composer, focus: _focus, changed: () => setState(() {}));

  late final _beat = ConnectionBeat(() {
    if (mounted) setState(() {});
  });
  final _slow = SlowSends();

  /// Goals just sent from here, by request: each fades in once.
  final _arriving = <int, DateTime>{};

  /// What was new in a goal when it was last opened from here.
  final _opened = <String, DateTime>{};

  /// The dials turned since the last goal went.
  TermsChoice? _picked;

  /// The box kept a goal that never left the phone.
  bool _unsent = false;

  /// The goal that just landed from this box, while its light is on it.
  ({String goal, DateTime at})? _lit;

  /// The return from offline the foot has finished saying.
  int? _seenBack;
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

  /// When the channel was read as this screen opened.
  DateTime? _left;

  _Read? _read;
  late final AppLifecycleListener _lifecycle;

  @override
  Dictation get dictation => _dictation;
  @override
  FocusNode get boxFocus => _focus;
  @override
  Future<List<Attachment>?> pickMedia(BuildContext context, List<Attachment> attached) =>
      widget.pickMedia(context, attached);
  @override
  Future<List<PickedFile>?> pickFiles() => widget.pickFiles();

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

  bool get _canSend => _canStart && _dictation.idle && (_composer.text.trim().isNotEmpty || attached.isNotEmpty);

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
      front: () => ModalRoute.of(context)?.isCurrent ?? true,
    )..addListener(_deskChanged);
    _desk.dictation.addListener(_deskChanged);
    _seenBack = widget.state.sentBack?.seq;
    _composer.addListener(_repaint);
    _focus.onKeyEvent = (_, event) => _mentions.onKey(widget.state, _mention, event);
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
    if (_dictation.voicing && widget.voice == null) _dictation.drop();
    _beat.note(old.state.connection, widget.state.connection);
    if (widget.state.sentBack case final back? when back.seq != old.state.sentBack?.seq) {
      _backTimer?.cancel();
      _backTimer = Timer(backSaidFor, () {
        if (mounted) setState(() => _seenBack = back.seq);
      });
    }
    final channel = _channel;
    if (channel == null || identical(old.state, widget.state)) return;
    final before = _newGoals(old.state, channel);
    final now = _newGoals(widget.state, channel);
    final requests = {for (final post in now) post.request};
    _slow.keep({for (final post in widget.state.pendingPosts(channel)) post.request});
    _arriving.removeWhere((_, at) => !_fresh(at));
    for (final post in now) {
      if (!before.any((other) => other.request == post.request)) _arriving[post.request] = DateTime.now();
    }
    for (final post in before) {
      final goal = post.postedId;
      if (goal == null || requests.contains(post.request)) continue;
      _lit = (goal: goal, at: DateTime.now());
    }
  }

  static bool _fresh(DateTime at) => DateTime.now().difference(at) < AtMotion.tEnter * 2;

  /// Posts to the channel that will open a goal and have not shown as one.
  static List<PendingPost> _newGoals(AppState state, String channel) =>
      [for (final post in state.pendingPosts(channel)) if (post.thread == null) post];

  @override
  void dispose() {
    _markRead();
    widget.shareNotes?.removeListener(_shareNoted);
    if (_watched case final channel?) widget.onUnwatch(channel);
    _lifecycle.dispose();
    _beat.dispose();
    _backTimer?.cancel();
    _slow.dispose();
    _desk.dispose();
    _aside.dispose();
    _goalFacts.dispose();
    _dictation.dispose();
    _composer.dispose();
    _focus.dispose();
    _here.dispose();
    _canvas.dispose();
    super.dispose();
  }

  void _repaint() {
    if (!mounted) return;
    _mentions.typed();
    setState(() {});
  }

  void _shareNoted() {
    final line = widget.shareNotes?.value;
    if (!mounted || line == null) return;
    widget.shareNotes?.value = null;
    _desk.say(line);
  }

  void _deskChanged() {
    if (mounted) setState(() {});
  }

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
    if (!_postGoal(words, notes: [for (final card in _desk.picked) ?card.note?.id])) return false;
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
  bool get _layered => _desk.typing != null || _desk.gathered.isNotEmpty || _docked;

  /// Closes the topmost thing open over the canvas; false when nothing is.
  bool _stepOut() {
    if (_desk.typing != null) {
      _desk.commit();
    } else if (_desk.gathered.isNotEmpty) {
      _desk.clear();
    } else if (_docked) {
      _closeDock();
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

  MentionMatches? get _mention => _mentions.matches(widget.state, _workspace);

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
  bool _postGoal(String typed, {List<Attachment> media = const [], List<String> notes = const []}) {
    final workspace = _workspace;
    final channel = _channel;
    if (workspace == null || channel == null) return false;
    final posted = postedText(widget.state, typed, channelMentionRows(workspace));
    final terms = _terms;
    final sent = widget.onPost(
      channel,
      posted.text,
      mentions: posted.mentions,
      media: media,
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

  void _send() {
    if (!_canSend) return;
    if (!_postGoal(_composer.text.trim(), media: attached)) {
      setState(() => _unsent = true);
      return;
    }
    _dials.currentState?.close();
    _composer.clear();
    setState(() {
      attached = const [];
      fileNote = null;
      _unsent = false;
    });
    _dictation.clearNote();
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
      _card = item.key;
      _offer = null;
      _queue.done = false;
    });
    _aim(item);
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
  }

  /// The camera goes to what the card is about, above the dock.
  void _aim(Waiting item) {
    final still = MediaQuery.disableAnimationsOf(context);
    switch (item) {
      case AskWaiting(ask: Ask(:final goal?, :final task)):
        final row = _read?.canvas.goal(goal)?.tasks.indexWhere((each) => each.id == task?.id) ?? -1;
        _canvas.reveal(goal, row: row < 0 ? null : row, down: row < 0 ? 0.14 : 0.22, still: still);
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
      read = _read = _Read(widget.state, widget.workspaceId);
      _readBack(read);
      _desk.read(read.aside);
      _publish(read.aside);
    }
    final aside = read.aside;
    // Something brought in or shelved shows the canvas even before a lead does.
    final listed = !read.model.led && !read.model.loading && aside.loose.isEmpty && aside.tray.isEmpty && aside.shelf.isEmpty;
    final canvas = read.canvas;
    final attention = _readQueue(canvas);
    _publishFacts(workspace, read.model);
    // The canvas has no box, so a mic left open on the list's would have nowhere to show.
    if (!listed && _dictation.voicing) _afterFrame(_dictation.drop);
    final view = listed ? null : _dockView(attention);
    _attention = attention;
    final head = CanvasHead(
      where: '// ${widget.state.host} [ ${widget.state.session} ]',
      name: workspace.label,
      onBack: widget.onBack,
      questions: attention.asks.length,
      waiting: attention.waiting,
      moved: attention.moved.length,
      said: attentionSaid(attention),
      onWaiting: listed ? null : _openDock,
      onFit: listed ? null : () => _canvas.fit(still: MediaQuery.disableAnimationsOf(context)),
      onSettings: _channel == null || widget.onSettings == null
          ? null
          : () {
              _focus.unfocus();
              widget.onSettings?.call();
            },
    );
    final body = listed
        ? _back(_list(workspace, read))
        : CanvasSurface(
            state: widget.state,
            model: canvas,
            aside: aside,
            desk: _desk,
            corner: aside.shelf.isEmpty ? null : ShelfButton(shelf: aside.shelf, onTap: () => unawaited(_shelf())),
            logged: read.log != null,
            controller: _canvas,
            memory: _memory,
            closeDock: () {
              if (!_docked) return false;
              _closeDock();
              return true;
            },
            unread: _unread,
            lit: _litNow(),
            onOpenGoal: _openGoal,
            onAsk: _askOn,
            onSteer: _steer,
            onOpenAgent: _openAgent,
          );
    final foot = _channel == null ? null : _foot(workspace, read, attention, canvas: !listed);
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
                  // The dock lies over the canvas and the box, never the head.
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
            if (_stepOut()) {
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
    widget.onOpenAgent(pane);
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
          // The box lets go first, or it would raise the keyboard again on
          // the way back.
          onTap: () {
            _focus.unfocus();
            widget.onOpenAgent(pane);
          },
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

  Widget _foot(Workspace workspace, _Read read, Attention attention, {required bool canvas}) {
    final channel = _channel!;
    final mention = canvas ? null : _mention;
    final pending = _newGoals(widget.state, channel);
    // A note being typed has the keyboard.
    final typing = _desk.typing != null;
    return Container(
      decoration: BoxDecoration(border: Border(top: BorderSide(color: AtColors.line))),
      padding: EdgeInsets.only(bottom: bottomGap(context)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (pending.isNotEmpty) KeyedSubtree(key: const ValueKey('pending'), child: _pending(pending)),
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
            row: _leftRow(read, attention),
          ),
          if (canvas && !typing && widget.asks != null)
            Padding(
              key: const ValueKey('canvas foot'),
              padding: const EdgeInsets.fromLTRB(AtSpace.edgeInput, AtSpace.space2, AtSpace.edgeInput, 0),
              child: CanvasFoot(
                desk: _desk,
                refusals: widget.state.canvasRefusals(channel),
                onAddToGoal: () => unawaited(_addToGoal()),
                onSort: () => unawaited(_sort()),
                onSettings: widget.onVoiceSettings,
              ),
            ),
          if (!canvas) ..._box(workspace, read.model, mention),
        ],
      ),
    );
  }

  /// The box under the list of a workspace with no canvas yet: its first goal
  /// has no notes to start from.
  List<Widget> _box(Workspace workspace, WorkspaceModel model, MentionMatches? mention) => [
        _notes(),
        if (mention != null)
          RiseIn(
            key: const ValueKey('mention'),
            child: MentionList(
              state: widget.state,
              rows: mention.rows,
              query: mention.query,
              selected: _mentions.selected(mention),
              onPick: (pane) => _mentions.pick(widget.state, pane),
              stale: !_live,
            ),
          ),
        Padding(
          key: const ValueKey('box'),
          padding: const EdgeInsets.fromLTRB(AtSpace.edgeInput, AtSpace.space2, AtSpace.edgeInput, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              ReceiverLine(NewGoalReceiver(workspace.label, hasLead: _hasLead(model))),
              TermDials(
                key: _dials,
                choice: _terms,
                remembered: rememberedDials(_stored),
                onChanged: (choice) => setState(() => _picked = choice),
                box: _row(),
              ),
            ],
          ),
        ),
      ];

  /// What is left once you said you were done, and how what waited on the
  /// phone went when devbox came back.
  Widget? _leftRow(_Read read, Attention attention) {
    final back = widget.state.sentBack;
    final returned = back != null && back.seq != _seenBack;
    final said = returned
        ? [
            'back online',
            if (back.sent > 0) '${back.sent} sent',
            if (back.stale > 0) '${back.stale} no longer asked',
          ].join(' · ')
        : _queue.done && !_docked
            ? leftLine(widget.state, _channel, read.canvas, attention)
            : null;
    if (said == null) return null;
    return Padding(
      padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, AtSpace.space2, AtSpace.edgeSheet, 0),
      child: Semantics(liveRegion: true, child: Lbl(said, color: AtColors.ink, maxLines: 2)),
    );
  }

  /// Goals on their way, right above the box, newest at the foot.
  Widget _pending(List<PendingPost> pending) => ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.3),
        child: ListView.builder(
          shrinkWrap: true,
          reverse: true,
          padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, AtSpace.space2, AtSpace.edgeSheet, 0),
          itemCount: pending.length,
          itemBuilder: (context, i) {
            final post = pending[pending.length - 1 - i];
            final sentAt = _arriving[post.request];
            return PendingPostBlock(
              key: ValueKey('pending ${post.request}'),
              state: widget.state,
              post: post,
              slow: _slow,
              arriving: sentAt != null && _fresh(sentAt),
              onRetry: widget.onRetryPost,
              onDelete: widget.onDeletePost,
              onArrived: () => _arriving.remove(post.request),
            );
          },
        ),
      );

  Widget _notes() => Padding(
        key: const ValueKey('notes'),
        padding: const EdgeInsets.symmetric(horizontal: AtSpace.edgeInput),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (attached.isNotEmpty) AttachedStrip(media: attached, onRemove: unattach, onAdd: openAttach),
            if (fileNote case final note?)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: BlurIn(key: ValueKey(note), child: FileNote(text: note)),
              ),
            if (_dictation.note case final note?)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: VoiceNoteLine(note: note, onSettings: widget.onVoiceSettings),
              ),
            if (_unsent) const Padding(padding: EdgeInsets.only(bottom: 8), child: unsentNote),
          ],
        ),
      );

  Widget _row() => Semantics(
        // Nothing on screen hints at the swipes; screen readers get them as actions.
        customSemanticsActions: !_live || !_dictation.idle
            ? null
            : {
                const CustomSemanticsAction(label: 'Attach media or files'): openAttach,
                if (widget.voice != null) const CustomSemanticsAction(label: 'Dictate a message'): startVoice,
              },
        child: Focus(
          focusNode: _dictation.focusNode,
          child: ComposerRow(
            controller: _composer,
            focus: _focus,
            hint: 'What do you want done?',
            enter: EnterSlot(onSend: _canSend ? _send : null, sendName: 'Send the goal'),
            dictation: _dictation,
            tray: attachCurve,
            trayOpen: attachOpen,
            attach: true,
            mic: widget.voice != null,
            onAttach: openAttach,
            onInsert: insertContent,
            onMic: _live ? startVoice : null,
            wrapper: (row) => Listener(
              onPointerDown: (event) => swipeFrom = event.position,
              onPointerUp: swipeEnd,
              onPointerCancel: (_) => swipeFrom = null,
              child: row,
            ),
          ),
        ),
      );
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
