/// A goal (decisions CH, CK, CS): a short head pinned above the log that
/// unfolds to its actions, the tasks folded to one line, the conversation with
/// its lead opened at the end, and the question that waits for you docked over
/// the box.
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/rendering.dart' show CustomSemanticsAction;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../design/layout.dart';
import '../design/pane.dart';
import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/attach_files.dart';
import '../state/derive.dart';
import '../state/goal_conversation.dart';
import '../state/goal_terms.dart';
import '../state/media.dart';
import '../state/since_left.dart';
import '../state/workspace_goals.dart';
import '../voice/voice_input.dart';
import 'attach_menu.dart' show pickPhoneFiles;
import 'box_attach.dart';
import 'canvas/goal_beside.dart' show BesideBack;
import 'composer.dart';
import 'connection_line.dart';
import 'conversation.dart';
import '../design/focus_ring.dart';
import 'fold_slot.dart';
import 'frame_safe.dart';
import 'goal_actions.dart';
import 'goal_calm.dart';
import 'insets.dart';
import 'markdown_view.dart';
import 'mention_list.dart';
import 'menu_parts.dart' show BlurIn;
import 'pending_post.dart';
import 'question_block.dart';
import 'quiet_lines.dart';
import 'receiver_line.dart';
import 'surface.dart';

/// Sends what a goal's box or its question holds into [thread] of [channel];
/// false keeps the draft.
typedef GoalReply = bool Function(
  String channel,
  String text, {
  required String thread,
  List<String> mentions,
  List<Attachment> media,
  bool resume,
  String? agrees,
  HardLineAnswer? hardline,
});

class GoalScreen extends StatefulWidget {
  const GoalScreen({
    required this.state,
    required this.workspaceId,
    required this.goalId,
    required this.onBack,
    required this.onOpenAgent,
    required this.onOpenTerminal,
    required this.onWatch,
    required this.onUnwatch,
    required this.onPost,
    required this.onResume,
    required this.onRetryPost,
    required this.onDeletePost,
    required this.onRetry,
    this.asked,
    this.onCloseGoal,
    this.onClearGoalClose,
    this.onSettings,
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

  /// The goal's number, without `#`.
  final String goalId;

  /// The task whose question was named on the way here, a notification's: it
  /// is docked first while it waits, even if an older one does too.
  final String? asked;

  /// Back leads to the goal's workspace.
  final VoidCallback onBack;

  /// An agent's name or `@name`: its peek (decision CJ).
  final ValueChanged<Pane> onOpenAgent;

  /// A stalled goal's way to its lead's terminal (decision BY).
  final ValueChanged<Pane> onOpenTerminal;

  /// The host streams a channel's log only while it is watched.
  final ValueChanged<String> onWatch;
  final ValueChanged<String> onUnwatch;

  final GoalReply onPost;
  final bool Function(String channel, String task) onResume;
  final void Function(PendingPost) onRetryPost;
  final void Function(PendingPost) onDeletePost;
  final VoidCallback onRetry;

  /// Asks the host to close a goal (decision CS); the head unfolds to it.
  /// Null leaves the head as it is.
  final bool Function(String channel, String goal)? onCloseGoal;

  /// Forgets why a goal was not closed, as its head folds.
  final void Function(String goal)? onClearGoalClose;

  /// The workspace's channel settings (decision BU).
  final VoidCallback? onSettings;

  final Future<List<Attachment>?> Function(BuildContext context, List<Attachment> attached) pickMedia;
  final Future<List<PickedFile>?> Function() pickFiles;
  final VoiceInput? voice;
  final VoidCallback? onVoiceSettings;

  /// When a channel, or one goal in it, was last read (decision BK).
  final DateTime? Function(String channel, String? goal)? readAt;
  final void Function(String channel, String goal, DateTime at)? onRead;

  final ValueChanged<String>? onReadOlder;
  final ValueChanged<String>? onRetryOlder;

  @override
  State<GoalScreen> createState() => _GoalScreenState();
}

/// The goal read once per change of the fleet or the log, so typing and the
/// box's motion never read the log again (docs/workloop/PERFORMANCE.md).
final class _Read {
  factory _Read(AppState state, String workspaceId, String goalId) {
    final log = _logOf(state, workspaceId);
    final held = log?.held ?? const <ChannelEntry>[];
    final goal = held.whereType<ChannelGoal>().where((goal) => goal.id == goalId).firstOrNull;
    final entries = goal == null ? const <ChannelEntry>[] : goalEntries(log?.ordered ?? held, goalId, writes: true);
    final summary = workspaceModel(state, workspaceId).goals.where((g) => g.id == goalId).firstOrNull;
    final tasks = {
      for (final entry in entries)
        if (entry is ChannelTask) entry.id: entry,
    };
    // A question is docked once the log holds it: what kind it is, a hard
    // line or not, comes with the log.
    Hold? holdOf(String task) => task == goalId ? goal?.hold : tasks[task]?.hold;
    final questions = [
      for (final question in summary?.questions ?? const <WaitingQuestion>[])
        if (holdOf(question.task) case final hold? when !hold.answered) question,
    ];
    final waiting = {for (final question in questions) question.task};
    final items = goal == null ? const <GoalItem>[] : goalConversation(goal, entries, waiting: waiting);
    return _Read._(
      workspaces: state.workspaces,
      log: log,
      goal: goal,
      summary: summary,
      tasks: tasks,
      questions: questions,
      waiting: waiting,
      items: items,
      logged: {
        for (final entry in entries)
          if (entry is ChannelMessage) entry.id,
      },
      plan: goalPlan(entries, waiting: waiting),
      seen: held.isEmpty ? null : held.map(ChannelLog.logTime).reduce(math.max),
    );
  }

  _Read._({
    required this.workspaces,
    required this.log,
    required this.goal,
    required this.summary,
    required this.tasks,
    required this.questions,
    required this.waiting,
    required this.items,
    required this.logged,
    required this.plan,
    required this.seen,
  });

  final List<Workspace> workspaces;
  final ChannelLog? log;
  final ChannelGoal? goal;
  final WorkspaceGoal? summary;
  final Map<String, ChannelTask> tasks;

  /// Oldest first.
  final List<WaitingQuestion> questions;
  final Set<String> waiting;
  final List<GoalItem> items;

  /// The ids of the goal's messages the log holds.
  final Set<String> logged;
  final List<GoalTask> plan;

  /// How many hard-line answers the log holds for each task.
  late final answers = {
    for (final item in items.whereType<GoalAnswered>())
      item.task: items.whereType<GoalAnswered>().where((other) => other.task == item.task).length,
  };

  /// The newest entry of the log, in the board's time.
  final int? seen;

  static ChannelLog? _logOf(AppState state, String workspaceId) {
    final channel = state.channelOf(workspaceId)?.id;
    return channel == null ? null : state.channelById(channel);
  }

  bool holds(AppState state, String workspaceId) =>
      identical(workspaces, state.workspaces) && identical(log, _logOf(state, workspaceId));

  /// What the end of the conversation is, to tell new output from a redraw.
  String get tail {
    final last = items.lastOrNull;
    final said = last is GoalRun ? last.messages.length : 0;
    return '${items.length} ${last?.key} $said ${goal == null ? '' : goalSaid(goal!)}';
  }
}

/// One row of the view's list.
typedef _Row = ({String anchor, Widget Function() build});

enum _Seat { head, log, foot }

/// The pinned head, the log and the foot under the rail. The foot is laid out
/// first, as zen's: a tall question shrinks to the view rather than push the
/// box off. The head takes at most half of what the foot leaves it, and
/// scrolls; the log has the rest.
class _Seats extends MultiChildLayoutDelegate {
  @override
  void performLayout(Size size) {
    final width = BoxConstraints.tightFor(width: size.width);
    var foot = 0.0;
    if (hasChild(_Seat.foot)) {
      foot = layoutChild(_Seat.foot, width.copyWith(maxHeight: size.height)).height;
      positionChild(_Seat.foot, Offset(0, size.height - foot));
    }
    var head = 0.0;
    if (hasChild(_Seat.head)) {
      final room = math.max(0.0, math.min(size.height / 2, size.height - foot));
      head = layoutChild(_Seat.head, width.copyWith(maxHeight: room)).height;
      positionChild(_Seat.head, Offset.zero);
    }
    layoutChild(_Seat.log, BoxConstraints.tight(Size(size.width, math.max(0, size.height - head - foot))));
    positionChild(_Seat.log, Offset(0, head));
  }

  @override
  bool shouldRelayout(_Seats old) => false;
}

/// The rows as laid out from one reading of the goal. A row is built when the
/// list first asks for it and kept, so typing and the box's motion leave the
/// conversation's rows as they are.
final class _Laid {
  _Laid(this.read, this.folds, this.from, this.live, this.posts, this._rows, this.dividerAt)
      : _drawn = List.filled(_rows.length, null),
        keyed = {for (final (i, row) in _rows.indexed) ValueKey(row.anchor): i};

  final _Read read;
  final int folds;
  final DateTime? from;
  final bool live;
  final List<PendingPost> posts;
  final List<_Row> _rows;
  final List<Widget?> _drawn;
  final Map<Key, int> keyed;
  final int? dividerAt;

  int get length => _rows.length;

  String anchor(int row) => _rows[row].anchor;

  int indexOf(String? anchor) => anchor == null ? -1 : _rows.indexWhere((row) => row.anchor == anchor);

  Widget operator [](int row) => _drawn[row] ??= KeyedSubtree(key: ValueKey(anchor(row)), child: _rows[row].build());
}

class _GoalScreenState extends State<GoalScreen>
    with TickerProviderStateMixin, BoxAttach<GoalScreen>, ConversationScroll<GoalScreen>, FrameSafeState<GoalScreen> {
  final _composer = TextEditingController();
  final _focus = FocusNode();
  final _center = GlobalKey();
  final _sinceKey = GlobalKey();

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

  /// Replies just sent from here, by request: each fades in once.
  final _arriving = <int, DateTime>{};

  /// The folds you opened: the plan, its tasks, `details` and what is in it.
  final _unfolded = <String>{};
  int _folds = 0;

  /// The head is unfolded to the goal's actions.
  bool _actions = false;
  BesideBack? _beside;

  /// The task whose question the box answers (a board hold's Reply).
  String? _reply;

  /// The box kept a reply that never left the phone.
  bool _unsent = false;

  /// The answer you just gave, whose line fades in once.
  ({String task, DateTime at})? _answered;

  /// The channel whose log is watched.
  String? _watched;

  /// Where `since you left` counts from, until you reply or answer.
  DateTime? _from;
  bool _opened = false;
  bool _left = false;

  _Read? _read;
  _Laid? _laid;
  int _split = 0;
  int? _dividerAt;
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

  @override
  String get scrollKey => 'goal:${widget.workspaceId}#${widget.goalId}';

  Workspace? get _workspace => widget.state.workspaceById(widget.workspaceId);
  String? get _channel => widget.state.channelOf(widget.workspaceId)?.id;
  bool get _live => widget.state.connection == Connection.live;

  /// Why the host could not serve the log, until the next batch (decision BH).
  String? get _boardFailure => _read?.log?.failure;

  bool get _canSend =>
      _live &&
      _channel != null &&
      _read?.goal != null &&
      _boardFailure == null &&
      _dictation.idle &&
      (_composer.text.trim().isNotEmpty || attached.isNotEmpty);

  _Read _current() {
    final read = _read;
    if (read != null && read.holds(widget.state, widget.workspaceId)) return read;
    return _read = _Read(widget.state, widget.workspaceId, widget.goalId);
  }

  @override
  void initState() {
    super.initState();
    _composer.addListener(_repaint);
    _focus.onKeyEvent = (_, event) => _mentions.onKey(widget.state, _mention, event);
    _watch();
    _current();
    _lifecycle = AppLifecycleListener(
      onPause: () {
        if (ModalRoute.of(context)?.isCurrent ?? true) _markRead();
      },
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => _open());
  }

  void _watch() {
    final channel = _channel;
    if (channel == _watched) return;
    if (_watched case final old?) widget.onUnwatch(old);
    _watched = channel;
    if (channel == null) return;
    _from = widget.readAt?.call(channel, widget.goalId) ?? widget.readAt?.call(channel, null);
    widget.onWatch(channel);
  }

  void _markRead() {
    final channel = _watched;
    final seen = _read?.seen;
    if (channel != null && seen != null && _read?.goal != null) {
      widget.onRead?.call(channel, widget.goalId, DateTime.fromMillisecondsSinceEpoch(seen * 1000));
    }
  }

  /// The conversation opens at `since you left` when something is new, else
  /// where it was left, which for a first visit is its end.
  void _open() {
    if (!mounted) return;
    final read = _current();
    if (read.goal == null) {
      _seek();
      return;
    }
    _opened = true;
    final laid = _laid;
    if (laid?.dividerAt case final at?) {
      openAtDivider(_sinceKey, index: at, count: laid?.length ?? 0);
    } else {
      _from = null;
      restoreScroll();
    }
  }

  /// A goal older than what the log holds is read back to; one the whole log
  /// does not hold is gone, and Back leads to its workspace.
  void _seek() {
    final channel = _channel;
    final log = _read?.log;
    if (channel == null || log == null || log.olderFailure != null) return;
    if (!log.start) {
      widget.onReadOlder?.call(channel);
    } else if (!_left) {
      _left = true;
      widget.onBack();
    }
  }

  @override
  void didUpdateWidget(GoalScreen old) {
    super.didUpdateWidget(old);
    _watch();
    if (_dictation.voicing && widget.voice == null) _dictation.drop();
    _beat.note(old.state.connection, widget.state.connection);
    if (identical(old.state, widget.state)) return;
    final channel = _channel;
    final before = channel == null ? const <PendingPost>[] : _posts(old.state, channel, _read);
    final tail = _read?.tail;
    final read = _current();
    final now = channel == null ? const <PendingPost>[] : _posts(widget.state, channel, read);
    _slow.keep({for (final post in now) post.request});
    if (read.goal == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _seek();
      });
      return;
    }
    if (!_opened) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _open());
      return;
    }
    final sent = [
      for (final post in now)
        if (!before.any((other) => other.request == post.request)) post.request,
    ];
    if (sent.isEmpty && before.length == now.length && tail == read.tail) return;
    final wasFollowing = following;
    final glide = wasFollowing && sent.isNotEmpty && !MediaQuery.disableAnimationsOf(context);
    if (glide) {
      _arriving.removeWhere((_, at) => !_fresh(at));
      for (final request in sent) {
        _arriving[request] = DateTime.now();
      }
    }
    arrived(wasFollowing: wasFollowing, tailChanged: true, glide: glide);
  }

  static bool _fresh(DateTime at) => DateTime.now().difference(at) < AtMotion.tEnter * 2;

  /// The replies on their way in this goal's thread and its tasks'.
  List<PendingPost> _posts(AppState state, String channel, _Read? read) => [
        for (final post in state.pendingPosts(channel))
          if (post.thread == widget.goalId || (read?.tasks.containsKey(post.thread) ?? false)) post,
      ];

  @override
  void dispose() {
    _beside?.goalFirst = false;
    _markRead();
    if (_watched case final channel?) widget.onUnwatch(channel);
    _lifecycle.dispose();
    _beat.dispose();
    _slow.dispose();
    _dictation.dispose();
    _composer.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _repaint() {
    if (!mounted) return;
    _mentions.typed();
    redraw();
  }

  MentionMatches? get _mention => _mentions.matches(widget.state, _workspace);

  void _toggle(String key) => setState(() {
        if (!_unfolded.remove(key)) _unfolded.add(key);
        _folds++;
      });

  void _setActions(bool open) {
    if (!open) widget.onClearGoalClose?.call(widget.goalId);
    setState(() {
      _actions = open;
      // The plan's row gives the actions its place.
      _folds++;
    });
  }

  void _back() => _actions && _read?.goal != null ? _setActions(false) : widget.onBack();

  void _closeGoal() {
    // A hold that outlives the fold closes nothing.
    final channel = _channel;
    if (_actions && channel != null) widget.onCloseGoal?.call(channel, widget.goalId);
  }

  void _openMention(String paneId) {
    if (widget.state.paneById(paneId) case final pane?) widget.onOpenAgent(pane);
  }

  Pane? _paneOf(Author? author) => switch (author) {
        AgentAuthor(:final pane?) => widget.state.paneById(pane),
        _ => null,
      };

  String? _leadName(ChannelGoal goal) {
    final lead = goal.lead;
    return lead == null ? null : authorName(widget.state, lead);
  }

  String _asker(Author author) {
    final name = authorName(widget.state, author);
    return name.isEmpty ? 'an agent' : name;
  }

  void _answeredNow(String task) {
    setState(() {
      _from = null;
      _answered = (task: task, at: DateTime.now());
      if (_reply == task) _reply = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) toBottom();
    });
  }

  void _hardLine(String task, HardLineAnswer answer) {
    final channel = _channel;
    if (channel == null || !widget.onPost(channel, '', thread: task, hardline: answer)) return;
    _answeredNow(task);
  }

  void _resume(String task) {
    final channel = _channel;
    if (channel == null || !widget.onResume(channel, task)) return;
    _answeredNow(task);
  }

  void _startReply(String task) {
    setState(() => _reply = task);
    _focus.requestFocus();
  }

  void _agree(String readback) {
    final channel = _channel;
    if (channel == null) return;
    final sent = widget.onPost(channel, 'Looks right', thread: widget.goalId, agrees: readback);
    setState(() => _unsent = !sent);
  }

  void _send() {
    if (!_canSend) return;
    final workspace = _workspace;
    final channel = _channel;
    final read = _read;
    if (workspace == null || channel == null || read == null) return;
    final reply = _reply;
    final posted = postedText(widget.state, _composer.text.trim(), channelMentionRows(workspace));
    final sent = widget.onPost(
      channel,
      posted.text,
      thread: reply ?? widget.goalId,
      mentions: posted.mentions,
      media: attached,
      resume: reply != null && read.waiting.contains(reply),
    );
    if (!sent) {
      setState(() => _unsent = true);
      return;
    }
    _composer.clear();
    setState(() {
      attached = const [];
      fileNote = null;
      _reply = null;
      _unsent = false;
      _from = null;
    });
    _dictation.clearNote();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !gliding) toBottom();
    });
  }

  @override
  Widget build(BuildContext context) {
    final workspace = _workspace;
    if (workspace == null) {
      return GoneScreen(label: '// workspace', text: 'This workspace is gone.', onBack: widget.onBack);
    }
    // Rebuilds as a screen over this one leaves.
    ModalRoute.isCurrentOf(context);
    final read = _current();
    final rows = _layOut(read);
    final unfolded = _actions && read.goal != null;
    _beside = BesideBack.maybeOf(context);
    _beside?.goalFirst = unfolded;
    final head = switch ((read.goal, read.summary)) {
      (final goal?, _) => _head(goal, read),
      (null, final summary?) => _title(summary.row.title),
      _ => null,
    };
    final column = AtColumn(
      child: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _rail(workspace),
            Expanded(
              child: CustomMultiChildLayout(
                delegate: _Seats(),
                children: [
                  if (head != null)
                    LayoutId(
                      id: _Seat.head,
                      child: DecoratedBox(
                        decoration: BoxDecoration(border: Border(bottom: BorderSide(color: AtColors.line))),
                        child: SingleChildScrollView(primary: false, child: head),
                      ),
                    ),
                  LayoutId(
                    id: _Seat.log,
                    child: Stack(
                      children: [
                        Positioned.fill(child: _conversation(rows)),
                        // Over the list, so its swipe is first in the arena; every
                        // other touch goes through.
                        Positioned.fill(child: _swipes(const SizedBox.expand())),
                      ],
                    ),
                  ),
                  if (_channel != null) LayoutId(id: _Seat.foot, child: _foot(workspace, read)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    return PopScope(
      canPop: !unfolded,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _setActions(false);
      },
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): _back},
        child: Focus(
          autofocus: true,
          child: ColoredBox(color: AtColors.bg, child: AtPaneSeat(child: column)),
        ),
      ),
    );
  }

  Widget _swipes(Widget child) => SurfaceZone(
        dir: 1,
        begin: () => SurfaceHandle.of(context)?.swipeAway(),
        allow: (at) => !scrollsBack(at, viewId: View.of(context).viewId),
        child: child,
      );

  Widget _rail(Workspace workspace) => Padding(
        padding: const EdgeInsets.fromLTRB(AtSpace.space1, AtSpace.space2, AtSpace.space1, AtSpace.space2),
        child: Row(
          children: [
            _RailKey(label: 'Back to the workspace', glyph: GlyphShape.back, onTap: _back),
            const SizedBox(width: AtSpace.space1),
            // The number is what tells two goals apart: only the name is cut.
            Expanded(
              child: HeadCut(
                head: workspace.label,
                tail: TextSpan(text: ' › #${widget.goalId}'),
                style: AtText.label.copyWith(color: AtColors.mu),
              ),
            ),
            if (widget.onSettings case final open? when _channel != null)
              _RailKey(label: 'Workspace settings', glyph: GlyphShape.settings, onTap: open),
          ],
        ),
      );

  Widget _conversation(_Laid rows) => Listener(
        onPointerDown: (_) => setAttach(false),
        child: withNewBelow(
          followed(
            SelectionArea(
              child: MentionOpener(
                open: _openMention,
                child: LazyLog(
                  controller: log,
                  padding: const EdgeInsets.only(bottom: AtSpace.space5),
                  count: rows.length,
                  center: _split,
                  centerKey: _center,
                  rowAt: (i) => rows[i],
                  indexOf: (key) => rows.keyed[key],
                ),
              ),
            ),
          ),
        ),
      );

  /// The view's rows and where the lazy list is centred among them.
  _Laid _layOut(_Read read) {
    final channel = _channel;
    final posts = channel == null ? const <PendingPost>[] : _posts(widget.state, channel, read);
    final held = _laid;
    if (held != null &&
        identical(held.read, read) &&
        held.folds == _folds &&
        held.from == _from &&
        held.live == _live &&
        listEquals(held.posts, posts)) {
      return held;
    }
    final built = _rowsOf(read, posts);
    final laid = _Laid(read, _folds, _from, _live, posts, built, _dividerAt);
    var first = laid.indexOf(centerAnchor);
    if (first < 0 && centerAnchor == null) first = laid.indexOf(savedAnchor);
    if (first < 0) first = math.max(0, laid.length - logTail);
    // Until the goal is read there is no row to measure from.
    centerAnchor = read.goal == null || laid.length == 0 ? null : laid.anchor(first);
    _split = laid.length == 0 ? 0 : first;
    if (!_opened && read.goal != null && _dividerAt == null) openInPlace();
    return _laid = laid;
  }

  List<_Row> _rowsOf(_Read read, List<PendingPost> posts) {
    _dividerAt = null;
    final goal = read.goal;
    if (goal == null) {
      return [
        if (read.log?.olderFailure != null)
          (
            anchor: 'older',
            build: () => _inset(OlderFailedLine(
                  onRetry: switch (_channel) {
                    final channel? => () => widget.onRetryOlder?.call(channel),
                    null => null,
                  },
                )),
          ),
      ];
    }
    final rows = <_Row>[
      if (read.plan.isNotEmpty)
        (anchor: 'plan', build: () => _Fold(open: !_actions, child: () => _plan(goal, read)))
      else if (!goal.isFinished && goal.lead != null)
        (anchor: 'plan', build: () => _Fold(open: !_actions, child: () => _planning(goal))),
    ];
    _talk(rows, goal, read);
    if (goalSaid(goal) case final line?) {
      rows.add((anchor: 'said', build: () => _inset(_Event(line))));
    }
    final answers = {...read.answers};
    for (final post in posts) {
      final task = post.thread;
      final answer = post.hardline;
      // An answer to a hard line has no words of its own: it reads as the
      // line the host will write, and only one that did not arrive offers
      // itself again.
      if (task != null && answer != null && (post.delivery == Delivery.sending || post.delivery == Delivery.checking)) {
        if (read.logged.contains(post.postedId)) continue;
        final nth = answers[task] = (answers[task] ?? 0) + 1;
        rows.add((anchor: 'answer $task $nth', build: () => _answerLine(goal, task, allowed: answer != HardLineAnswer.deny)));
      } else {
        rows.add((anchor: 'pending ${post.request}', build: () => _inset(_pending(post))));
      }
    }
    return rows;
  }

  /// The conversation's rows. A goal that rests draws one line while it works
  /// and keeps what its agents said behind `details` (decision BY); what you
  /// said and what asks you stay out.
  void _talk(List<_Row> rows, ChannelGoal goal, _Read read) {
    final rests = goalRests(goal) && !(goal.state == TaskState.done && goal.receipt == null);
    final from = _from;
    final since = rests || from == null ? null : goalSince(read.items, from.millisecondsSinceEpoch ~/ 1000);
    final newer = <GoalRun, bool>{};
    var later = false;
    for (final item in read.items.reversed) {
      if (item is! GoalRun) continue;
      newer[item] = later;
      later = true;
    }
    void add(GoalItem item) {
      rows.add((anchor: item.key, build: () => _inset(_item(goal, item, followed: item is GoalRun && (newer[item] ?? false)))));
      final readback = readBackWaits(goal) ? goal.readback?.id : null;
      if (item is GoalRun && readback != null && item.messages.any((m) => m.id == readback)) {
        rows.add((anchor: 'readback', build: () => _inset(ReadBackAnswers(onAgree: _live ? () => _agree(readback) : null, onChange: _focus.requestFocus))));
      }
    }

    if (!rests) {
      for (final (i, item) in read.items.indexed) {
        if (i == since) {
          _dividerAt = rows.length;
          rows.add((
            anchor: 'since',
            build: () => _inset(SinceLine(key: _sinceKey, ago: from == null ? null : sinceLabel(DateTime.now().difference(from)))),
          ));
        }
        add(item);
      }
      if (goal.stalled) rows.add((anchor: 'stalled', build: () => _inset(_stalled(goal))));
      return;
    }
    final opening = read.items.firstOrNull;
    if (opening != null) add(opening);
    final rest = read.items.skip(1);
    _resting(rows, goal, [for (final item in rest) if (item is GoalRun) item]);
    for (final item in rest) {
      if (item is! GoalRun) add(item);
    }
  }

  /// The calm line (or the receipt), then `details` with the agreed read-back
  /// and what the agents said.
  void _resting(List<_Row> rows, ChannelGoal goal, List<GoalRun> folded) {
    if (goal.state == TaskState.done) {
      final url = goal.receipt?.pr?.url;
      rows.add((
        anchor: 'receipt',
        build: () => _inset(ReceiptCard(
              goal: goal,
              onOpenPr: url == null ? null : () => unawaited(launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication)),
            )),
      ));
    } else if (goal.stalled) {
      rows.add((anchor: 'stalled', build: () => _inset(_stalled(goal))));
    } else if (goal.state != TaskState.blocked) {
      if (goal.terms case final terms?) {
        rows.add((anchor: 'rest', build: () => _inset(RestLine(text: restLine(terms), note: parkedLine(goal)))));
      }
    }
    rows.add((
      anchor: 'details',
      build: () => _inset(CalmFold(
            open: _unfolded.contains('details'),
            label: 'details',
            onTap: () => _toggle('details'),
            child: Lbl('details'),
          )),
    ));
    if (!_unfolded.contains('details')) return;
    final readback = goal.readback?.id;
    final agreed = [
      for (final run in folded)
        for (final message in run.messages)
          if (message.id == readback) message.text,
    ].firstOrNull;
    if (agreed != null) {
      rows.add((
        anchor: 'agreed',
        build: () => _inset(AgreedReadBack(
              goal: goal,
              text: channelText(widget.state, agreed),
              open: _unfolded.contains('agreed'),
              onTap: () => _toggle('agreed'),
            )),
      ));
    }
    for (final (i, run) in folded.indexed) {
      final said = [for (final message in run.messages) if (message.id != readback) message];
      if (said.isEmpty) continue;
      final item = GoalRun(key: run.key, at: run.at, by: run.by, messages: said);
      rows.add((anchor: run.key, build: () => _inset(_item(goal, item, followed: i < folded.length - 1))));
    }
  }

  static Widget _inset(Widget child) =>
      Padding(padding: const EdgeInsets.symmetric(horizontal: AtSpace.edgeSheet), child: child);

  Widget _item(ChannelGoal goal, GoalItem item, {required bool followed}) => switch (item) {
        GoalYours(:final at, :final text, :final media, :final answered) => YouBlock(
            label: youLabel(context, at: at, answered: answered),
            text: channelMarkup(widget.state, text),
            media: media,
            outlined: false,
          ),
        final GoalRun run => _run(goal, run, followed: followed),
        GoalAsked(:final task, :final by, :final waits) =>
          _Event('${_asker(by)} asked about #$task${waits ? ' · waiting for you, below' : ''}', held: waits),
        GoalAnswered(:final task, :final allowed) => _answerLine(goal, task, allowed: allowed, inset: false),
        GoalWrote(:final name, :final words) => _Event('you wrote to $name directly · “${channelText(widget.state, words)}”'),
      };

  Widget _answerLine(ChannelGoal goal, String task, {required bool allowed, bool inset = true}) {
    final lead = _leadName(goal);
    final answered = _answered;
    final line = _Event(
      'you ${allowed ? 'allowed' : 'denied'} #$task${lead == null ? '' : ' · $lead carries on'}',
      fresh: answered != null && answered.task == task && _fresh(answered.at),
      takeFocus: !_focus.hasFocus,
    );
    return inset ? _inset(line) : line;
  }

  /// One author's messages under their name; a long one folds once a newer one
  /// follows it, as zen's replies do.
  Widget _run(ChannelGoal goal, GoalRun run, {required bool followed}) {
    final name = authorName(widget.state, run.by);
    final lead = goal.lead;
    final label = lead != null && sameAuthor(run.by, lead) ? '$name · lead' : name;
    final pane = _paneOf(run.by);
    final head = Lbl(label);
    return Padding(
      padding: const EdgeInsets.only(top: AtSpace.space4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (pane == null)
            head
          else
            SelectionContainer.disabled(
              child: Semantics(
                button: true,
                label: 'Open $name',
                excludeSemantics: true,
                onTap: () => widget.onOpenAgent(pane),
                child: Pressable(onTap: () => widget.onOpenAgent(pane), child: head),
              ),
            ),
          for (final (i, message) in run.messages.indexed)
            Padding(
              padding: EdgeInsets.only(top: i == 0 ? AtSpace.space1 : AtSpace.space2),
              child: ReplyText(
                key: ValueKey(message.id),
                text: channelMarkup(widget.state, message.text),
                media: message.media,
                foldable: followed || i < run.messages.length - 1,
              ),
            ),
        ],
      ),
    );
  }

  Widget _stalled(ChannelGoal goal) {
    final pane = _paneOf(goal.lead);
    return RestLine(
      text: '${stalledLine(goalHolder(widget.state, goal))}.',
      onTerminal: pane == null ? null : () => widget.onOpenTerminal(pane),
    );
  }

  Widget _pending(PendingPost post) {
    final sentAt = _arriving[post.request];
    return PendingPostBlock(
      state: widget.state,
      post: post,
      slow: _slow,
      arriving: sentAt != null && _fresh(sentAt),
      onRetry: widget.onRetryPost,
      onDelete: widget.onDeletePost,
      onArrived: () => _arriving.remove(post.request),
    );
  }

  Widget _title(String title) => Padding(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, AtSpace.space2, AtSpace.edgeSheet, AtSpace.space4),
        child: Semantics(header: true, child: Text(title, style: _titleStyle(title))),
      );

  /// A title too long to head the view reads as body (decision BV).
  static TextStyle _titleStyle(String title) =>
      title.runes.length > titleMax ? AtText.body : AtText.title.copyWith(fontWeight: FontWeight.w300, height: 1.25);

  Widget _head(ChannelGoal goal, _Read read) {
    final said = titleAndDetail(channelText(widget.state, goal.text)).$1;
    final title = said.isEmpty ? 'attached media' : said;
    final needs = read.summary?.row.state == GoalRowState.needsYou;
    final state = needs
        ? TaskState.blocked
        : goal.state == TaskState.blocked
            ? TaskState.working
            : goal.state;
    final stalled = !needs && goal.stalled;
    final lead = _leadName(goal);
    final result = goalResult(goal);
    final line = [
      stalled ? 'stalled' : goalStateWord(state),
      if (lead != null) 'lead $lead',
      if (result != null && result.isNotEmpty) result,
    ].join(' · ');
    final terms = goal.terms;
    final unfolds = widget.onCloseGoal != null;
    final words = Padding(
      padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, AtSpace.space2, AtSpace.edgeSheet, AtSpace.space4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: Semantics(header: true, child: Text(title, style: _titleStyle(title)))),
              if (unfolds) ...[
                const SizedBox(width: AtSpace.space2),
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: _Chevron(open: _actions, shut: 0, opened: 0.5),
                ),
              ],
            ],
          ),
          const SizedBox(height: AtSpace.space2),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: AtSpace.space1),
                child: _dot(stalled ? TaskState.failed : state),
              ),
              const SizedBox(width: AtSpace.space2),
              Expanded(child: Lbl(line, maxLines: 4)),
            ],
          ),
          if (terms != null) ...[
            const SizedBox(height: AtSpace.space2),
            Lbl(termsCaption(terms), maxLines: 3),
          ],
        ],
      ),
    );
    if (!unfolds) return words;
    // While this phone's close is in flight the goal already reads canceled.
    final close = widget.state.closes[goal.id];
    final closing = close != null && close.failure == null;
    final terminal = goal.isFinished && !closing ? null : _paneOf(goal.lead);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _swipes(
          _FoldKey(
            open: _actions,
            header: true,
            label: [title, line, if (terms != null) termsCaption(terms)].join(', '),
            onTap: () => _setActions(!_actions),
            child: words,
          ),
        ),
        _Fold(
          open: _actions,
          child: () => GoalActions(
            state: widget.state,
            goal: goal,
            onClose: _closeGoal,
            onTerminal: terminal == null ? null : () => widget.onOpenTerminal(terminal),
          ),
        ),
      ],
    );
  }

  static Widget _dot(TaskState state) => StatusDot(
        blocked: state == TaskState.blocked,
        color: switch (state) {
          TaskState.blocked => AtColors.need,
          TaskState.working => AtColors.stWorking,
          TaskState.done => AtColors.stDone,
          TaskState.failed => AtColors.stFailed,
          TaskState.waiting || TaskState.ready || TaskState.canceled => AtColors.stIdle,
        },
      );

  /// The plan's fold takes this line's place, so it stands as tall.
  Widget _planning(ChannelGoal goal) => Container(
        constraints: const BoxConstraints(minHeight: AtSizes.hit),
        padding: const EdgeInsets.symmetric(horizontal: AtSpace.edgeSheet, vertical: AtSpace.space2),
        decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: Color(0x00000000)))),
        alignment: Alignment.centerLeft,
        child: Lbl('// ${_leadName(goal)} is planning the tasks', maxLines: 2),
      );

  Widget _plan(ChannelGoal goal, _Read read) {
    final open = _unfolded.contains('plan');
    final summary = planSummary(read.plan, waiting: read.waiting);
    final count = '// tasks · ${summary.done} of ${summary.total} done';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _FoldKey(
          open: open,
          label: '$count, ${summary.words}',
          onTap: () => _toggle('plan'),
          child: Container(
            constraints: const BoxConstraints(minHeight: AtSizes.hit),
            padding: const EdgeInsets.symmetric(horizontal: AtSpace.edgeSheet, vertical: AtSpace.space2),
            decoration: BoxDecoration(border: Border(bottom: BorderSide(color: AtColors.line))),
            child: Row(
              children: [
                Expanded(child: Lbl(count)),
                const SizedBox(width: AtSpace.space2),
                _dot(summary.state),
                const SizedBox(width: AtSpace.space2),
                Lbl(summary.words),
                const SizedBox(width: AtSpace.space2),
                _Chevron(open: open),
              ],
            ),
          ),
        ),
        _Fold(
          open: open,
          child: () => Builder(
            builder: (context) {
              final ids = _idColumn(context, read.plan);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [for (final task in read.plan) _task(task, read, ids)],
              );
            },
          ),
        ),
      ],
    );
  }

  /// The `#N` column every task of the plan starts after: the design's 36, and
  /// wider when the board's longest number or the phone's text needs it.
  static double _idColumn(BuildContext context, List<GoalTask> plan) {
    final longest = plan.fold('', (held, t) => t.task.id.length > held.length ? t.task.id : held);
    final painter = TextPainter(
      text: TextSpan(text: '#$longest', style: AtText.label),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final width = painter.width.ceilToDouble();
    painter.dispose();
    return width.clamp(36, 96);
  }

  Widget _task(GoalTask held, _Read read, double ids) {
    final task = held.task;
    final key = 'task ${task.id}';
    final open = _unfolded.contains(key);
    final state = planState(task, waiting: read.waiting);
    final by = taskHolder(widget.state, task);
    final line = '${goalStateWord(state)}${by.isEmpty ? '' : ' · $by'}';
    final title = channelText(widget.state, task.title);
    final agent = _paneOf(task.holder);
    return DecoratedBox(
      key: ValueKey(key),
      decoration: BoxDecoration(border: Border(bottom: BorderSide(color: AtColors.line))),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _FoldKey(
            open: open,
            label: '#${task.id} $title, $line',
            onTap: () => _toggle(key),
            child: Container(
              constraints: const BoxConstraints(minHeight: 52),
              padding: const EdgeInsets.symmetric(horizontal: AtSpace.edgeSheet, vertical: AtSpace.space2),
              child: Row(
                children: [
                  SizedBox(width: ids, child: Lbl('#${task.id}')),
                  const SizedBox(width: AtSpace.space2),
                  // One line as drawn; the task unfolded says all of it.
                  Expanded(
                    child: Text(
                      title,
                      style: AtText.ui,
                      maxLines: open ? null : 1,
                      overflow: open ? null : TextOverflow.ellipsis,
                    ),
                  ),
                  const SizedBox(width: AtSpace.space2),
                  _dot(state),
                  const SizedBox(width: AtSpace.space2),
                  ConstrainedBox(constraints: const BoxConstraints(maxWidth: 140), child: Lbl(line)),
                  const SizedBox(width: AtSpace.space2),
                  _Chevron(open: open),
                ],
              ),
            ),
          ),
          _Fold(
            open: open,
            child: () => Padding(
              padding: EdgeInsets.fromLTRB(AtSpace.edgeSheet + ids + AtSpace.space2, 0, AtSpace.edgeSheet, AtSpace.space4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (held.notes.isEmpty) Lbl('// nothing said yet'),
                  for (final (i, note) in held.notes.indexed)
                    Padding(
                      padding: EdgeInsets.only(top: i == 0 ? 0 : AtSpace.space3),
                      child: _note(note),
                    ),
                  if (task.result case final result? when result.isNotEmpty && (task.state == TaskState.done || task.state == TaskState.failed))
                    _result(task.state == TaskState.done ? 'result' : 'reason', task.id, channelText(widget.state, result)),
                  if (agent != null) _AgentLink(name: agentName(widget.state, agent), onTap: () => widget.onOpenAgent(agent)),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _result(String verb, String task, String text) {
    final key = '$verb $task';
    return QuietResult(
      key: ValueKey(key),
      verb: verb,
      text: text,
      open: _unfolded.contains(key),
      onChanged: (open) => open ? _unfolded.add(key) : _unfolded.remove(key),
    );
  }

  Widget _note(TaskNote note) {
    final text = channelMarkup(widget.state, note.text);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Lbl(authorName(widget.state, note.by)),
        const SizedBox(height: AtSpace.space1),
        if (text.isNotEmpty) MarkdownView(text),
        if (note.media.isNotEmpty) ReplyMedia(media: note.media, hasText: text.isNotEmpty),
      ],
    );
  }

  /// The question the dock shows (decision CK): the one named on the way here,
  /// else the oldest.
  WaitingQuestion? _docked(_Read read) =>
      read.questions.where((question) => question.task == widget.asked).firstOrNull ?? read.questions.firstOrNull;

  Widget? _question(_Read read, WaitingQuestion? question) {
    final goal = read.goal;
    if (goal == null || question == null) return null;
    final task = question.task;
    final title = task == goal.id ? titleAndDetail(goal.text).$1 : read.tasks[task]?.title ?? '';
    final hard = switch (goal.hardline) {
      final ask? when ask.task == task && !ask.parked => ask,
      _ => null,
    };
    final live = _live && _boardFailure == null;
    final held = hard == null ? null : heldFor(goal);
    return QuestionBlock(
      arrivalKey: task,
      agent: _asker(question.by),
      task: (id: task, title: channelText(widget.state, title)),
      waiting: read.questions.length,
      live: live,
      ask: hard == null
          ? OpenHoldAsk(
              channelMarkup(widget.state, question.text),
              onResume: () => _resume(task),
              onReply: () => _startReply(task),
            )
          : HoldAsk(channelText(widget.state, hard.words)),
      onAnswer: (answer) {
        switch (answer) {
          case AllowAnswer():
            _hardLine(task, HardLineAnswer.allowOnce);
          case DenyAnswer():
            _hardLine(task, HardLineAnswer.deny);
          case PickAnswer() || ReplyAnswer():
            break;
        }
      },
      trailing: hard == null
          ? null
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (held != null) ...[
                  Lbl(held),
                  Text('The other tasks are done.', style: AtText.small.copyWith(color: AtColors.mu)),
                ],
                WidenFold(
                  key: ValueKey('widen $task'),
                  goal: goal.id,
                  kind: hard.kind,
                  onWiden: live ? () => _hardLine(task, HardLineAnswer.widen) : null,
                ),
              ],
            ),
    );
  }

  Widget _foot(Workspace workspace, _Read read) {
    final channel = _channel!;
    final mention = _mention;
    final goal = read.goal;
    final docked = _docked(read);
    final question = _question(read, docked);
    return Container(
      decoration: BoxDecoration(border: Border(top: BorderSide(color: AtColors.line))),
      padding: EdgeInsets.only(bottom: bottomGap(context)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // The question gives way to a short view, and the mention list does
          // while it is open; the box under them never does.
          Flexible(
            key: const ValueKey('dock'),
            flex: mention == null ? 1 : 0,
            child: FoldSlot(row: question == null ? null : _Dock(child: question)),
          ),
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
          _notes(read),
          if (mention != null)
            Flexible(
              key: const ValueKey('mention'),
              child: RiseIn(
                child: MentionList(
                  state: widget.state,
                  rows: mention.rows,
                  query: mention.query,
                  selected: _mentions.selected(mention),
                  onPick: (pane) => _mentions.pick(widget.state, pane),
                  stale: !_live,
                ),
              ),
            ),
          Padding(
            key: const ValueKey('box'),
            padding: const EdgeInsets.fromLTRB(AtSpace.edgeInput, AtSpace.space2, AtSpace.edgeInput, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ReceiverLine(GoalReplyReceiver(
                  goal: widget.goalId,
                  lead: goal == null || goal.isFinished ? null : _leadName(goal),
                )),
                const SizedBox(height: AtSpace.space2),
                _box(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// What stands above the box: the reply context, the attached strip and the
  /// one-line notes.
  Widget _notes(_Read read) {
    final reply = _reply;
    final holder = switch (reply == null ? null : reply == read.goal?.id ? read.goal?.hold : read.tasks[reply]?.hold) {
      final hold? => authorName(widget.state, hold.by),
      null => '',
    };
    return Padding(
      key: const ValueKey('notes'),
      padding: const EdgeInsets.symmetric(horizontal: AtSpace.edgeInput),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FoldSlot(
            key: const ValueKey('reply'),
            row: reply == null
                ? null
                : SizedBox(
                    height: AtSizes.hit,
                    child: Row(
                      children: [
                        Expanded(child: Lbl('reply · #$reply $holder'.trim())),
                        _RailKey(label: 'Close the reply context', glyph: GlyphShape.close, onTap: () => setState(() => _reply = null)),
                      ],
                    ),
                  ),
          ),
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
  }

  Widget _box() => Semantics(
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
            hint: 'Reply to the goal',
            enter: EnterSlot(onSend: _canSend ? _send : null, sendName: 'Send the reply'),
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

/// A 44px glyph key: Back, the settings, a context's close.
class _RailKey extends StatelessWidget {
  const _RailKey({required this.label, required this.glyph, required this.onTap});

  final String label;
  final GlyphShape glyph;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        container: true,
        button: true,
        label: label,
        excludeSemantics: true,
        onTap: onTap,
        child: FocusRing(
          onActivate: onTap,
          child: Pressable(
            onTap: onTap,
            child: SizedBox.square(dimension: AtSizes.hit, child: Center(child: Glyph(glyph))),
          ),
        ),
      );
}

/// A line that opens and shuts what is under it.
class _FoldKey extends StatelessWidget {
  const _FoldKey({required this.open, required this.label, required this.onTap, required this.child, this.header = false});

  final bool header;

  final bool open;
  final String label;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) => SelectionContainer.disabled(
        child: Semantics(
          container: true,
          button: true,
          header: header,
          expanded: open,
          label: label,
          excludeSemantics: true,
          onTap: onTap,
          child: FocusRing(
            onActivate: onTap,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              onTap: onTap,
              child: child,
            ),
          ),
        ),
      );
}

/// A chevron that turns as its fold opens: right to down unless told.
class _Chevron extends StatelessWidget {
  const _Chevron({required this.open, this.shut = -0.25, this.opened = 0});

  final bool open;

  /// In turns from pointing down.
  final double shut;
  final double opened;

  @override
  Widget build(BuildContext context) => AnimatedRotation(
        turns: open ? opened : shut,
        duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : AtMotion.tFade,
        curve: AtMotion.easeOut,
        child: Glyph(GlyphShape.chevronDown, size: 16, color: AtColors.mu),
      );
}

/// The design's fold: the space opens in `--t-enter` on ease-out and closes in
/// `--t-close` on ease-in-out, the words leaving ahead of it. What is shut is
/// not built.
class _Fold extends StatefulWidget {
  const _Fold({required this.open, required this.child});

  final bool open;
  final Widget Function() child;

  @override
  State<_Fold> createState() => _FoldState();
}

class _FoldState extends State<_Fold> with SingleTickerProviderStateMixin {
  late final _run = AnimationController(vsync: this, duration: AtMotion.tEnter, reverseDuration: AtMotion.tClose)
    ..addStatusListener((status) {
      if (status.isDismissed && mounted) setState(() {});
    });
  late final _size = CurvedAnimation(parent: _run, curve: AtMotion.easeOut, reverseCurve: const FlippedCurve(AtMotion.easeInOut));
  late final _words = CurvedAnimation(parent: _run, curve: AtMotion.easeOut, reverseCurve: const Interval(0.45, 1));

  @override
  void initState() {
    super.initState();
    if (widget.open) _run.value = 1;
  }

  @override
  void didUpdateWidget(_Fold old) {
    super.didUpdateWidget(old);
    if (old.open == widget.open) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _run.value = widget.open ? 1 : 0;
    } else if (widget.open) {
      unawaited(_run.forward());
    } else {
      unawaited(_run.reverse());
    }
  }

  @override
  void dispose() {
    _size.dispose();
    _words.dispose();
    _run.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.open && _run.isDismissed) return const SizedBox.shrink();
    return ExcludeFocus(excluding: !widget.open, child: IgnorePointer(
      ignoring: !widget.open,
      child: ExcludeSemantics(
        excluding: !widget.open,
        child: SizeTransition(
          sizeFactor: _size,
          alignment: Alignment.topCenter,
          child: FadeTransition(opacity: _words, child: widget.child()),
        ),
      ),
    ));
  }
}

/// What happened, in time order: a quiet line, never a card.
class _Event extends StatefulWidget {
  const _Event(this.text, {this.held = false, this.fresh = false, this.takeFocus = false});

  final String text;

  /// A question that still waits for you.
  final bool held;

  /// The answer just given: it comes out of a 2px blur once, and takes the
  /// focus from the question that left.
  final bool fresh;
  final bool takeFocus;

  @override
  State<_Event> createState() => _EventState();
}

class _EventState extends State<_Event> {
  final _focus = FocusNode(skipTraversal: true);
  late final bool _fresh = widget.fresh;

  @override
  void initState() {
    super.initState();
    if (!_fresh || !widget.takeFocus) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final line = Padding(
      padding: const EdgeInsets.only(top: AtSpace.space4),
      child: Focus(
        focusNode: _focus,
        child: Semantics(
          container: true,
          child: Row(
            children: [
              if (widget.held) ...[
                StatusDot(blocked: true, color: AtColors.need),
                const SizedBox(width: AtSpace.space2),
              ],
              Flexible(child: Lbl(widget.text, maxLines: 6)),
            ],
          ),
        ),
      ),
    );
    if (!_fresh || MediaQuery.disableAnimationsOf(context)) return line;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: AtMotion.tFade,
      curve: AtMotion.easeOut,
      builder: (context, t, child) => Opacity(
        opacity: t,
        child: ImageFiltered(
          enabled: t < 1,
          imageFilter: ui.ImageFilter.blur(sigmaX: 2 * (1 - t), sigmaY: 2 * (1 - t)),
          child: child,
        ),
      ),
      child: line,
    );
  }
}

/// `codex-2 ›` under a task's notes: its agent's peek.
class _AgentLink extends StatelessWidget {
  const _AgentLink({required this.name, required this.onTap});

  final String name;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Align(
        alignment: Alignment.centerLeft,
        child: SelectionContainer.disabled(
          child: Semantics(
            container: true,
            button: true,
            label: 'Open $name',
            excludeSemantics: true,
            onTap: onTap,
            child: FocusRing(
              onActivate: onTap,
              child: Pressable(
                onTap: onTap,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: AtSizes.hit),
                  child: Align(
                    widthFactor: 1,
                    heightFactor: 1,
                    alignment: Alignment.centerLeft,
                    child: Text(
                      '$name ›',
                      style: AtText.mono.copyWith(color: AtColors.ink, decoration: TextDecoration.underline),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
}

/// The docked block, at most half of what the keyboard leaves.
class _Dock extends StatelessWidget {
  const _Dock({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(AtSpace.edgeInput, AtSpace.space2, AtSpace.edgeInput, 0),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: math.max(0, (media.size.height - media.viewInsets.bottom) * 0.5)),
        child: SingleChildScrollView(
          primary: false,
          child: child,
        ),
      ),
    );
  }
}
