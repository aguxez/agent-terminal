/// A workspace's channel (decision BG): the terminal's rail, the members'
/// tiles, the log of what its agents and its board did, and zen's box — the
/// same attach tray and mic, and no Stop in Enter's slot. The log and the box
/// behave as zen's do (decision BI), from the same pieces in
/// `conversation.dart`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/rendering.dart' show CustomSemanticsAction;
import 'package:flutter/gestures.dart' show LongPressGestureRecognizer;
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
import '../state/channel_reads.dart';
import '../state/derive.dart';
import '../state/goal_drop.dart';
import '../state/mention_mark.dart' show mentionMarkPattern;
import '../state/media.dart';
import '../state/since_left.dart' show sinceLabel;
import '../voice/voice_input.dart';
import 'attach_menu.dart' show pickPhoneFiles;
import 'box_attach.dart';
import 'composer.dart';
import 'connection_line.dart';
import 'conversation.dart';
import 'send_options.dart';
import 'goal_drop.dart';
import 'home.dart' show AgentTile, HoldName;
import 'insets.dart';
import 'media_sheet.dart';
import 'markdown_view.dart';
import 'media_tiles.dart';
import 'mention_list.dart';
import 'menu_parts.dart' show BlurIn, BlurOnChange;
import 'fold_slot.dart';
import 'page_turn.dart';
import 'quiet_lines.dart';
import 'surface.dart';
import 'switcher_layer.dart';
import 'goal_calm.dart';
import 'terms_line.dart';
import '../state/goal_terms.dart';

/// Posts what the box holds; false when it never left the phone.
typedef ChannelPost = bool Function(
  String text, {
  String? thread,
  List<String> mentions,
  List<Attachment> media,
  bool resume,
  GoalTerms? terms,
  String? agrees,
});


class ChannelScreen extends StatefulWidget {
  const ChannelScreen({
    required this.state,
    required this.workspaceId,
    required this.onBack,
    required this.onOpenAgent,
    required this.onWatch,
    required this.onUnwatch,
    required this.onPost,
    required this.onResume,
    required this.onRetryPost,
    required this.onDeletePost,
    required this.onRetry,
    this.focusTask,
    this.pickMedia = _mediaSheet,
    this.pickFiles = pickPhoneFiles,
    this.voice,
    this.onVoiceSettings,
    this.onWorkspaceMenu,
    this.onAgentMenu,
    this.switcherActive = false,
    this.onSwitcherActive,
    this.readAt,
    this.onRead,
    this.onReadOlder,
    this.onRetryOlder,
    this.onGoalMenu,
    this.onHardLine,
    this.onSettings,
    this.terms = const TermsChoice(),
    this.onTerms,
    super.key,
  });

  final AppState state;

  /// The workspace whose board this is; its channel id comes from the fleet.
  final String workspaceId;

  /// The head's Channel settings control (decision BU): opens the settings
  /// sheet. Null when the host cannot read them; the slot then stays empty.
  final VoidCallback? onSettings;

  /// The terms a new goal here starts on (decision BX), and where a change
  /// to them is remembered.
  final TermsChoice terms;
  final ValueChanged<TermsChoice>? onTerms;

  /// The hold Next opened on (decision BG): the log brings that task's
  /// question into view rather than landing at its end.
  final String? focusTask;
  final VoidCallback onBack;

  /// A member's tile: opens that agent's terminal.
  final void Function(Pane) onOpenAgent;

  /// The host streams the log only while the screen is in front.
  final VoidCallback onWatch;
  final VoidCallback onUnwatch;

  /// Sends what the box holds; false keeps the draft.
  final ChannelPost onPost;

  /// Lifts a task's hold with no words; false when the link cannot carry it.
  final bool Function(String task) onResume;

  /// Sends a post that never reached the board again.
  final void Function(PendingPost) onRetryPost;

  /// Takes a post that will not finish sending off this phone (decision CF).
  final void Function(PendingPost) onDeletePost;

  /// The connection line's Retry now (decision AN).
  final VoidCallback onRetry;

  /// Picks what the box carries, replacing what it holds; null keeps it.
  final Future<List<Attachment>?> Function(BuildContext context, List<Attachment> attached) pickMedia;

  /// The phone's document picker (decision AY); null when the user cancels.
  final Future<List<PickedFile>?> Function() pickFiles;

  /// Dictation (decision AF); without it the tray has no mic.
  final VoiceInput? voice;
  final VoidCallback? onVoiceSettings;

  /// Held in the pane switcher, as in zen: a workspace heading opens its
  /// menu, an agent row that agent's menu. Without them nothing holds.
  final ValueChanged<Workspace>? onWorkspaceMenu;
  final ValueChanged<Pane>? onAgentMenu;

  /// Holding a goal line opens its menu (decisions BP and BS); focus comes back
  /// to the line when it closes. A goal that is over has Close goal disabled.
  final FutureOr<void> Function(ChannelGoal)? onGoalMenu;

  /// Answers the hard-line question of a task held on one (decision BX); false
  /// when the link cannot carry it. Null leaves the question without answers.
  final bool Function(String task, HardLineAnswer answer)? onHardLine;

  /// The switcher's active-only pick (decision AZ), the same setting as zen's.
  final bool switcherActive;
  final ValueChanged<bool>? onSwitcherActive;

  /// When the channel (a null thread) or one of its threads was last open
  /// (decision BK); without it nothing reads as new.
  final DateTime? Function(String? thread)? readAt;

  /// The channel (a null thread) or a thread was open until [at].
  final void Function(String? thread, DateTime at)? onRead;

  /// Asks for the page before what the log holds (decision BN); without it
  /// the log holds what the host sent first.
  final VoidCallback? onReadOlder;

  /// `retry` on `earlier messages didn't load`.
  final VoidCallback? onRetryOlder;

  @override
  State<ChannelScreen> createState() => _ChannelScreenState();
}

Future<List<Attachment>?> _mediaSheet(BuildContext context, List<Attachment> attached) =>
    openMediaSheet(context, attached: attached);

/// What the log's rows read from the app's state: the channel's log, the
/// fleet that names and marks their authors, when workers joined, the
/// connection, and the posts on their way. A change to anything else (a
/// question, a turn in zen, a working line) leaves the rows as they are.
final class _Reads {
  _Reads(AppState state, this.log)
      : workspaces = state.workspaces,
        joined = state.joined,
        posts = state.posts,
        connection = state.connection;

  final ChannelLog? log;
  final List<Workspace> workspaces;
  final Map<String, DateTime> joined;
  final Map<int, PendingPost> posts;
  final Connection connection;

  bool same(_Reads other) =>
      identical(log, other.log) &&
      identical(workspaces, other.workspaces) &&
      identical(joined, other.joined) &&
      identical(posts, other.posts) &&
      connection == other.connection;
}

/// The log as rows: [split] of them sit above the center (older pages, nearest
/// the center last), the rest from it down; where the divider and the hold
/// sit among them.
final class _Rows {
  _Rows(
    this._rows, {
    required this.split,
    required this.above,
    required this.dividerAt,
    required this.holdAt,
    required this.keyed,
    this.question,
  }) : _drawn = List.filled(_rows.length, null);

  final List<Widget Function()> _rows;
  final List<Widget?> _drawn;
  final int split;
  final int above;
  final int? dividerAt;
  final int? holdAt;

  /// The goal's question, asked now: the row it sits at and the key it is
  /// drawn under, for the thread to open on it (decision BX).
  final ({int row, GlobalKey key})? question;

  /// Where each row drawn under a key of its own sits (a hold), so the list
  /// keeps its state when it moves.
  final Map<Key, int> keyed;

  int get length => _rows.length;

  /// A row is built when the list first asks for it and kept while these rows
  /// are: a thousand entries cost the few that are on screen.
  Widget operator [](int row) => _drawn[row] ??= _rows[row]();
}

/// A swipe right in a thread, which carries the screen's own travel.
final class _ThreadBack implements SurfaceGesture {
  _ThreadBack(this._screen) : carried = _screen._swipe.value;

  final _ChannelScreenState _screen;

  @override
  final double carried;

  @override
  void update(double travel) => _screen._swipe.value = travel;

  @override
  void settle({required bool lands, required double velocity}) {
    if (lands) {
      _screen._swipe
        ..stop()
        ..value = 0;
      _screen._closeThread();
      return;
    }
    _screen.springTo(_screen._swipe, 0, velocity, sideSpring);
  }

  @override
  void cancel() => _screen.springTo(_screen._swipe, 0, 0, sideSpring);
}

class _ChannelScreenState extends State<ChannelScreen> with TickerProviderStateMixin, BoxAttach<ChannelScreen>, ConversationScroll<ChannelScreen>, PaneSwitcherHost<ChannelScreen> {
  final _composer = TextEditingController();
  final _focus = FocusNode();
  late final _dictation = Dictation(
    vsync: this,
    voice: () => widget.voice,
    controller: _composer,
    boxFocus: _focus,
    reduceMotion: () => MediaQuery.disableAnimationsOf(context),
    canListen: () => _live,
  )..addListener(_repaint);

  /// The task the box answers: a hold's question, until it is sent or dropped.
  ChannelTask? _reply;

  /// The thread the screen shows in place of the channel's log: the task whose
  /// line was tapped, and the box addressed to it.
  ChannelTask? _thread;

  /// Decision CC: a thread's head rests folded to one line; only a tap changes it.
  bool _headOpen = false;

  /// Decision BS: a thread comes in from the right and the channel from the
  /// left, each time [_turn] counts up.
  int _turn = 0;
  double _turnFrom = 16;

  /// A swipe right in a thread: its travel in px; head, replies and box follow the finger.
  late final _swipe = AnimationController.unbounded(vsync: this);
  double _swipeWidth = 1;

  /// The open thread is a goal's (decision BO): [_thread] is its head, and
  /// the log holds its replies and its tasks.
  bool _goalThread = false;

  /// The goal's thread a task was opened from: Back returns there.
  ChannelTask? _parent;

  /// The `@` list's mark, and the box's text when Escape closed it.
  int _mentionSel = 0;
  String _mentionText = '';
  String? _mentionDismissed;

  /// The box kept a post that never left the phone.
  bool _unsent = false;

  /// Decision AN: `connected` stays on the connection line for a moment after a drop.
  late final _beat = ConnectionBeat(() {
    if (mounted) setState(() {});
  });

  /// Which posts on their way have waited long enough to say "sending".
  final _slow = SlowSends();

  /// Posts just sent from here, by request: each fades in once while the log
  /// glides up to make room.
  final _arriving = <int, DateTime>{};

  /// Next opened the channel on this hold and the log has not shown it yet.
  bool _seekHold = false;

  static bool _fresh(DateTime at) => DateTime.now().difference(at) < AtMotion.tEnter * 2;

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
  AppState get switcherState => widget.state;
  @override
  String? get switcherCurrent => null;

  /// Picking an agent opens its terminal, as a member's tile does.
  @override
  void switcherOpens(Pane pane) => widget.onOpenAgent(pane);
  @override
  ValueChanged<Workspace>? get switcherWorkspaceMenu => widget.onWorkspaceMenu;
  @override
  ValueChanged<Pane>? get switcherAgentMenu => widget.onAgentMenu;
  @override
  bool get switcherActiveOnly => widget.switcherActive;
  @override
  ValueChanged<bool>? get switcherOnActiveOnly => widget.onSwitcherActive;
  @override
  bool get switcherCanPull => _dictation.idle;

  /// The channel and each thread remember their own place.
  @override
  String? get scrollKey {
    final thread = _thread;
    return 'channel:${widget.workspaceId}${thread == null ? '' : '#${thread.id}'}';
  }

  /// The hold [ChannelScreen.focusTask] names, for bringing it into view once
  /// the log is laid out.
  final _holdKey = GlobalKey();

  /// The goal's question, asked now: a thread opens on it rather than at its
  /// end, where a lazy log would never build it (decision BX).
  final _questionKey = GlobalKey();

  /// The hard-line questions answered here, so a second tap cannot answer twice.
  final _answeredHardLines = <String>{};

  /// Decision BK: when you last had the channel open, read once as it opens.
  DateTime? _left;

  /// Where the channel's and the open thread's dividers count from, until
  /// you post or answer.
  DateTime? _channelFrom;
  DateTime? _threadFrom;

  /// Threads opened on this screen, and when: their counts start there.
  final _opened = <String, DateTime>{};
  final _sinceKey = GlobalKey();
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    log.addListener(_nearTop);
    _composer.addListener(_repaint);
    _focus.onKeyEvent = _onMentionKey;
    widget.onWatch();
    _seekHold = widget.focusTask != null;
    _drop.addListener(_dropMoved);
    _left = widget.readAt?.call(null);
    _channelFrom = _left;
    // The phone may be put away with the channel open: it was read until then,
    // unless a screen over it (a terminal Next opened) was what you read.
    _lifecycle = AppLifecycleListener(
      onPause: () {
        if (ModalRoute.of(context)?.isCurrent ?? true) _read();
      },
    );
    WidgetsBinding.instance.addPostFrameCallback((_) => _open());
  }

  /// The channel, and the thread open in it, were read up to what is on screen.
  void _read() {
    final seen = _seenUntil();
    if (seen == null) return;
    widget.onRead?.call(null, seen);
    final thread = _thread;
    if (thread != null) widget.onRead?.call(thread.id, seen);
  }

  /// The newest entry of the log, in the board's time; null before the log
  /// came. Reads are kept in the board's time because the phone's clock may
  /// be minutes off it, which would mark posts that came later as read.
  DateTime? _seenUntil() {
    final log = _log(widget.state);
    if (log.isEmpty) return null;
    final at = log.map(ChannelLog.logTime).reduce(math.max);
    return DateTime.fromMillisecondsSinceEpoch(at * 1000);
  }

  /// Where the log opens: on the hold Next named, else at `since you left`
  /// (decision BK), else where it was left.
  void _open() {
    if (!mounted) return;
    final entries = _entries(widget.state);
    final divider = _divider(entries);
    // Nothing new as the log arrives: what comes next comes while you watch.
    if (divider == null && entries.isNotEmpty) _channelFrom = null;
    if (_seekHold && _thread == null && _openGoalOf(widget.focusTask)) {
      // Opened inside the goal's thread, which seeks the hold itself.
    } else if (_seekHold) {
      _toHold();
    } else if (divider != null) {
      _openAtDivider();
    } else {
      restoreScroll();
    }
    // The log passes its top before it settles where it opens, so the read
    // of older pages waits for that (decision BN).
    if (entries.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _armed = true;
        _nearTop();
      });
    }
  }

  /// A goal's tasks and its hard-line question draw only in its thread
  /// (decision BO), so a hold [task] names there opens that thread. False when
  /// [task] is no goal's, or its goal is not in the loaded page.
  bool _openGoalOf(String? task) {
    if (task == null) return false;
    final log = _log(widget.state);
    String? goal;
    for (final entry in log) {
      if (entry is ChannelGoal && entry.id == task) {
        goal = task;
        break;
      }
      if (entry is ChannelTask && entry.id == task) goal = entry.goal;
    }
    if (goal == null) return false;
    for (final entry in log) {
      if (entry is ChannelGoal && entry.id == goal) {
        _openThread(goalHead(widget.state, entry), goal: true);
        return true;
      }
    }
    return false;
  }

  /// Older pages are read only once the log has opened where it opens.
  bool _armed = false;

  /// Scrolled near the top of what the channel's log holds, the page before
  /// it is asked for (decision BN).
  void _nearTop() {
    if (!_armed || _thread != null || !log.hasClients) return;
    if (log.position.pixels - log.position.minScrollExtent < _olderReach) widget.onReadOlder?.call();
  }

  static const _olderReach = 48.0;

  /// Where the divider goes in [entries], the log on screen; null for none.
  int? _divider(List<ChannelEntry> entries) {
    final from = _thread == null ? _channelFrom : _threadFrom;
    if (from == null) return null;
    return sinceIndex(entries, from.millisecondsSinceEpoch ~/ 1000, thread: _thread != null);
  }

  /// Posting or answering ends the catch-up: from here you are watching
  /// (decision BK, as AH in zen).
  void _dropCatchUp() {
    _channelFrom = null;
    _threadFrom = null;
  }

  /// How many replies [task]'s thread took since you last opened it, or, never
  /// opened, since you last had the channel open.
  int _newIn(List<ChannelEntry> log, String thread) {
    final since = _opened[thread] ?? widget.readAt?.call(thread) ?? _left;
    if (since == null) return 0;
    return newReplies(log, thread, since.millisecondsSinceEpoch ~/ 1000);
  }

  /// The drop over the log (decision 72): its pull, its count and where its
  /// strip ends.
  late final _drop = GoalDropController(this);
  final _stripBottom = ValueNotifier<double>(0);

  /// Back reads whether the drop is open, so the screen follows its flag.
  void _dropMoved() {
    if (mounted) setState(() {});
  }

  ({DropIndex index, List<ChannelEntry> log})? _dropped;

  DropIndex _dropIndex() {
    final log = _log(widget.state);
    final held = _dropped;
    if (held != null && identical(held.log, log)) return held.index;
    final index = DropIndex.of(log);
    _dropped = (index: index, log: log);
    return index;
  }

  /// What the strip pulls down: the channel's goals, or inside a goal its
  /// tasks; a task's own thread has no strip and no drop. Null when the level
  /// holds nothing to list.
  ({String level, String label, int count, int needs, bool goals, String? goal})? _dropLevel() {
    final thread = _thread;
    if (thread != null && !_goalThread) return null;
    final index = _dropIndex();
    final goals = thread == null;
    final id = thread?.id;
    final states = id == null
        ? [for (final goal in index.goals) goal.state]
        : [for (final task in index.tasks[id] ?? const <ChannelTask>[]) task.state];
    if (states.isEmpty) {
      if (_drop.open) WidgetsBinding.instance.addPostFrameCallback((_) => _drop.snapClosed());
      return null;
    }
    return (
      level: id == null ? 'channel' : 'goal $id',
      label: id == null ? 'Goals in this channel' : 'Tasks in #$id',
      count: states.where((s) => s.open).length,
      needs: states.where((s) => s == TaskState.blocked).length,
      goals: goals,
      goal: id,
    );
  }

  ({List<ChannelEntry> log, List<Workspace> workspaces, String level, int minute, List<DropRow> rows})? _dropBase;

  /// The drop's rows as the log holds them now: the parsing is kept while the
  /// log, the fleet and the minute stay, and only each row's new replies are
  /// counted again.
  List<DropRow> _dropRows(({String level, String label, int count, int needs, bool goals, String? goal}) level) {
    final state = widget.state;
    final log = _log(state);
    final now = DateTime.now();
    final minute = now.millisecondsSinceEpoch ~/ 60000;
    final index = _dropIndex();
    final held = _dropBase;
    final base = held != null &&
            identical(held.log, log) &&
            identical(held.workspaces, state.workspaces) &&
            held.level == level.level &&
            held.minute == minute
        ? held.rows
        : switch (level.goal) {
            final goal? => taskRows(state, index, goal, now: now),
            null => goalRows(state, index),
          };
    _dropBase = (log: log, workspaces: state.workspaces, level: level.level, minute: minute, rows: base);
    return withFresh(base, index, (thread) {
      final since = _opened[thread] ?? widget.readAt?.call(thread) ?? _left;
      return since == null ? null : since.millisecondsSinceEpoch ~/ 1000;
    });
  }

  /// A row of the drop opens its thread: a goal's, or a task's, whose Back
  /// returns to the goal it was opened from.
  void _openDrop(DropRow row) {
    final index = _dropIndex();
    _drop.settle(false);
    if (row.goal) {
      for (final goal in index.goals) {
        if (goal.id == row.id) _openThread(goalHead(widget.state, goal), goal: true);
      }
      return;
    }
    for (final task in index.tasks[_thread?.id] ?? const <ChannelTask>[]) {
      if (task.id == row.id) _openThread(task);
    }
  }

  @override
  void didUpdateWidget(ChannelScreen old) {
    super.didUpdateWidget(old);
    if (old.workspaceId != widget.workspaceId) {
      old.onUnwatch();
      widget.onWatch();
    }
    if (_dictation.voicing && widget.voice == null) {
      _dictation.drop();
      if (old.voice != null) unawaited(old.voice?.cancel());
    }
    _beat.note(old.state.connection, widget.state.connection);
    _logChanged(old.state);
  }

  /// The channel's whole log, as it is drawn. Sorting it and picking what the
  /// screen shows are answered again only for a log that changed: every key
  /// typed rebuilds the screen.
  List<ChannelEntry> _log(AppState state) {
    final id = state.channelOf(widget.workspaceId)?.id;
    final log = id == null ? null : state.channelById(id);
    if (log == null) return const <ChannelEntry>[];
    final held = _ordered;
    if (held != null && identical(held.log, log)) return held.entries;
    final entries = log.ordered;
    _ordered = (log: log, entries: entries);
    return entries;
  }

  ({ChannelLog log, List<ChannelEntry> entries})? _ordered;
  ({List<ChannelEntry> log, ChannelTask? thread, bool goal, List<ChannelEntry> entries})? _shown;

  /// What the log shows: the channel's entries, or one thread's.
  List<ChannelEntry> _entries(AppState state) {
    final thread = _thread;
    final log = _log(state);
    final held = _shown;
    if (held != null && identical(held.log, log) && identical(held.thread, thread) && held.goal == _goalThread) {
      return held.entries;
    }
    final entries = thread == null
        ? channelEntries(log)
        : _goalThread
            ? goalEntries(log, thread.id)
            : [
                for (final entry in log)
                  if (entry is ChannelMessage && entry.thread == thread.id) entry,
              ];
    _shown = (log: log, thread: thread, goal: _goalThread, entries: entries);
    return entries;
  }

  List<PendingPost> _posts(AppState state) {
    final id = state.channelOf(widget.workspaceId)?.id;
    final thread = _thread;
    return [
      for (final post in id == null ? const <PendingPost>[] : state.pendingPosts(id))
        // An answer to a hard line has no words of its own to draw: the host's
        // reply is its record, and only a failed one stays, with its retry.
        if ((thread == null || post.thread == thread.id) &&
            (post.hardline == null || post.delivery == Delivery.failed || post.delivery == Delivery.unconfirmed))
          post,
    ];
  }

  /// Zen's rule for new output (decision J): follow at the end, else
  /// `new below ↓`; your own post rises into place as sent (decision 75).
  void _logChanged(AppState before) {
    final then = _entries(before);
    final now = _entries(widget.state);
    final postsThen = _posts(before);
    final postsNow = _posts(widget.state);
    _slow.keep({for (final p in postsNow) p.request});
    final id = widget.state.channelOf(widget.workspaceId)?.id;
    final logThen = id == null ? null : before.channelById(id);
    final logNow = id == null ? null : widget.state.channelById(id);
    // An older page lands above: nothing new came, and what you read holds still.
    if (logThen != null &&
        logNow != null &&
        identical(logThen.entries, logNow.entries) &&
        postsThen.length == postsNow.length &&
        then.isNotEmpty) {
      if (logNow.older.length > logThen.older.length) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _nearTop();
        });
      }
      return;
    }
    if (then.length == now.length &&
        postsThen.length == postsNow.length &&
        (now.isEmpty ||
            identical(then.last, now.last) ||
            jsonEncode(then.last.toJson()) == jsonEncode(now.last.toJson()))) {
      return;
    }
    // The first batch: open where the log was left, or on the hold Next named.
    if (then.isEmpty && now.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _open());
      return;
    }
    final at = DateTime.now();
    final logged = {
      for (final e in now)
        if (e is ChannelGoal) e.id,
    };
    for (final post in postsThen) {
      final id = post.postedId;
      // Sending follows the goal into its thread (decision BO), once it
      // landed as one.
      if (id == null || post.terms == null || _thread != null || !logged.contains(id)) continue;
      if (postsNow.any((q) => q.request == post.request)) continue;
      final goal = now.whereType<ChannelGoal>().where((goal) => goal.id == id).firstOrNull;
      if (goal == null) continue;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _thread == null) _openThread(goalHead(widget.state, goal), goal: true);
      });
    }
    final wasFollowing = following;
    final sent = wasFollowing && !MediaQuery.disableAnimationsOf(context)
        ? [
            for (final p in postsNow)
              if (!postsThen.any((q) => q.request == p.request)) p.request,
          ]
        : const <int>[];
    if (sent.isNotEmpty) {
      _arriving.removeWhere((_, at) => !_fresh(at));
      for (final request in sent) {
        _arriving[request] = at;
      }
    }
    arrived(wasFollowing: wasFollowing, tailChanged: true, glide: sent.isNotEmpty);
  }

  @override
  void dispose() {
    _drop.dispose();
    _stripBottom.dispose();
    _swipe.dispose();
    for (final node in _goalFocus.values) {
      node.dispose();
    }
    _read();
    _lifecycle.dispose();
    widget.onUnwatch();
    _beat.dispose();
    _slow.dispose();
    _dictation.dispose();
    _composer.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _repaint() {
    if (!mounted) return;
    final text = _composer.text;
    if (text != _mentionText) {
      _mentionText = text;
      _mentionSel = 0;
      if (text != _mentionDismissed) _mentionDismissed = null;
    }
    setState(() {});
  }

  /// The members the `@` list offers for what the box holds, or null when it
  /// is closed.
  ({List<Pane> rows, String query})? get _mention {
    final workspace = _workspace;
    if (workspace == null) return null;
    final text = _composer.text;
    final query = mentionQuery(text);
    if (query == null || text == _mentionDismissed) return null;
    final rows = mentionRows(widget.state, channelMentionRows(workspace), query).take(mentionRowsMax).toList();
    return rows.isEmpty ? null : (rows: rows, query: query);
  }

  /// Picking a member leaves `@<name> ` where the partial was, and the list goes.
  void _pickMention(Pane pane) {
    final text = _composer.text;
    final start = mentionStart(text);
    if (start < 0) return;
    final next = '${text.substring(0, start)}@${agentName(widget.state, pane)} ';
    _composer.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    _mentionDismissed = null;
    _mentionText = next;
    _mentionSel = 0;
    setState(() {});
    _focus.requestFocus();
  }

  /// ↑ ↓ walk the list, Enter and Tab take the marked member, Escape closes it.
  /// The box's own Enter only adds a line, so the list takes the key first.
  KeyEventResult _onMentionKey(FocusNode node, KeyEvent event) {
    final list = _mention;
    if (list == null || event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown || key == LogicalKeyboardKey.arrowUp) {
      final step = key == LogicalKeyboardKey.arrowDown ? 1 : -1;
      setState(() => _mentionSel = (_mentionSel + step) % list.rows.length);
      return KeyEventResult.handled;
    }
    if (event is KeyRepeatEvent) return KeyEventResult.ignored;
    if (key == LogicalKeyboardKey.tab || key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
      _pickMention(list.rows[_mentionSel.clamp(0, list.rows.length - 1)]);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape) {
      setState(() => _mentionDismissed = _composer.text);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  ChannelSummary? get _summary => widget.state.channelOf(widget.workspaceId);

  /// Why the host could not serve the log, until the next batch (decision BH):
  /// the board is away, and the foot says so.
  String? get _boardFailure {
    final id = _summary?.id;
    return id == null ? null : widget.state.channelById(id)?.failure;
  }

  bool get _live => widget.state.connection == Connection.live;

  Workspace? get _workspace => widget.state.workspaceById(widget.workspaceId);

  bool get _canSend =>
      _live && _boardFailure == null && _dictation.idle && (_composer.text.trim().isNotEmpty || attached.isNotEmpty);

  /// Next's way in (decision BG): the question it opened on, brought into
  /// view where the log put it — no travel, the screen is new. With more
  /// below it, `new below ↓` says so, as zen's divider does (decision AH).
  void _toHold() {
    final held = _holdKey.currentContext;
    if (!mounted) return;
    _seekHold = false;
    if (held != null) {
      unawaited(Scrollable.ensureVisible(held, alignment: 0.2, duration: Duration.zero));
      _settleBelow();
      return;
    }
    final rows = _rows;
    final at = rows?.holdAt;
    if (rows != null && at != null) {
      // Below the rows that are laid out: aim at it and let the list settle
      // there. Not following, or the list's re-estimates during the seek send
      // it to the end instead.
      follow = false;
      seekRow(_holdKey, index: at, count: rows.length, alignment: 0.2, onSettled: _settleBelow);
    } else if (_entries(widget.state).isEmpty) {
      // The log has not come yet: wait for it.
      _seekHold = true;
    } else {
      // It came without the hold: open as usual.
      restoreScroll();
    }
  }

  /// A goal's question that asks now is what its thread opens on (decision
  /// BX): aimed at its row, as Next's hold is, rather than left at the end —
  /// a goal's rows can fill the log above it, and a lazy one never builds a
  /// row it is never scrolled to. False when this thread asks nothing.
  bool _openOnQuestion() {
    final rows = _rows;
    final question = rows?.question;
    if (rows == null || question == null) return false;
    follow = false;
    seekRow(question.key, index: question.row, count: rows.length, alignment: 0.2, onSettled: _settleBelow);
    return true;
  }

  /// A jump to a row that is not the end leaves `new below ↓` over the foot,
  /// as the divider's does.
  void _settleBelow() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final more = !atBottom;
      follow = !more;
      if (more != newBelow) setState(() => newBelow = more);
    });
  }

  void _openAtDivider() {
    final rows = _rows;
    openAtDivider(_sinceKey, index: rows?.dividerAt ?? 0, count: rows?.length ?? 0);
  }

  /// Out of a thread to the channel's log, where it was left; out of a task
  /// opened from a goal's thread, back to that thread.
  void _closeThread() {
    final thread = _thread;
    final seen = _seenUntil();
    if (thread != null && seen != null) {
      _opened[thread.id] = seen;
      widget.onRead?.call(thread.id, seen);
    }
    remember();
    switchLog();
    final parent = _parent;
    _drop.snapClosed();
    setState(() {
      _thread = parent;
      _headOpen = false;
      _goalThread = parent != null;
      _parent = null;
      _turn++;
      _turnFrom = -16;
      _threadFrom = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => restoreScroll());
  }

  @override
  Widget build(BuildContext context) {
    final workspace = _workspace;
    if (workspace == null) {
      return GoneScreen(label: '// channel', text: 'This workspace is gone.', onBack: widget.onBack);
    }
    final members = channelMembers(workspace);
    final thread = _thread;
    final drop = _dropLevel();
    final docked = drop != null && _docksBeside();
    final dot = thread == null ? channelState(members) : _taskState(thread.state);
    final column = AtColumn(
      child: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _rail(workspace, dot, thread?.state),
            Expanded(
              child: Stack(
                children: [
                  Positioned.fill(child: _swiped(_page(workspace, members, thread))),
                  // Over the log, so its swipe is first in the arena, ahead of the
                  // selection's own drag; the log below still gets every touch.
                  Positioned.fill(
                    child: SurfaceZone(
                      dir: 1,
                      begin: _beginBack,
                      allow: _backAllowed,
                      child: const SizedBox.expand(),
                    ),
                  ),
                  if (drop != null && !docked)
                    Positioned.fill(
                      child: GoalDropLayer(
                        controller: _drop,
                        top: _stripBottom,
                        level: drop.level,
                        label: drop.label,
                        rows: _dropRows(drop),
                        onOpen: _openDrop,
                      ),
                    ),
                ],
              ),
            ),
            if (drop == null || docked)
              _swiped(_foot(workspace))
            else
              Stack(
                children: [
                  _swiped(_foot(workspace)),
                  Positioned.fill(child: DropScrim(controller: _drop)),
                ],
              ),
          ],
        ),
      ),
    );
    final screen = ColoredBox(
      color: AtColors.bg,
      // One column on a medium window, and room for a docked pane (decision BD).
      child: AtPaneSeat(
        localDocked: switcherDocked && switcherOpen,
        child: _dropBeside(docked: docked, drop: drop, column: column),
      ),
    );
    // Back shuts an open switcher first, as in zen; in a thread it then goes
    // to the channel, as the rail's ← does.
    return PopScope(
      canPop: thread == null && !switcherOpen && !_drop.open,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_drop.open) {
          _drop.settle(false);
        } else if (switcherOpen) {
          closeSwitcher();
        } else if (_thread != null) {
          _closeThread();
        }
      },
      child: Stack(
        children: [
          Positioned.fill(
            // A sheet covers the log, so its voice goes with it; a docked
            // pane sits beside it and both stay readable (decision BD).
            child: ExcludeSemantics(excluding: switcherOpen && !switcherDocked, child: screen),
          ),
          switcherLayer(),
        ],
      ),
    );
  }

  /// What a swipe right carries: the channel's log, or the thread's head and replies.
  Widget _page(Workspace workspace, List<Pane> members, ChannelTask? thread) =>
    PageTurn(
      turn: _turn,
      from: _turnFrom,
      playOnMount: false,
      child: thread == null
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _memberStrip(members),
                Expanded(child: _logView(workspace, members)),
              ],
            )
          // Decision BL: the head takes at most 55% of the room
          // between the rail and the box; the log keeps the rest.
          : LayoutBuilder(
              builder: (context, room) => Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_goalThread) _memberStrip(members),
                  ConstrainedBox(
                    constraints: BoxConstraints(maxHeight: room.maxHeight * _headShare),
                    child: _threadHead(thread),
                  ),
                  Expanded(child: _logView(workspace, members)),
                ],
              ),
            ),
    );

  /// Decisions BS and BU: a swipe right anywhere in the log is back one level,
  /// a thread to its channel and the channel to Home, by BB's rule. A code
  /// block or a table that can still scroll back keeps its own swipe, and the
  /// box is below this zone, so it never starts one.
  SurfaceGesture? _beginBack() {
    if (_thread != null) {
      _swipeWidth = math.max(context.size?.width ?? 1, 1);
      _swipe.stop();
      return _ThreadBack(this);
    }
    return _surface?.swipeAway();
  }

  SurfaceSeat? get _surface => SurfaceHandle.of(context);

  bool _backAllowed(Offset at) => !scrollsBack(at, viewId: View.of(context).viewId);

  /// [child] carried by the edge swipe and faded with its distance. The
  /// wrappers stay when it rests, or [child] would remount at every release.
  Widget _swiped(Widget child) => AnimatedBuilder(
    animation: _swipe,
    builder: (context, child) => Opacity(
      opacity: sideFade(_swipe.value / _swipeWidth),
      child: Transform.translate(offset: Offset(_swipe.value, 0), child: child),
    ),
    child: RepaintBoundary(child: child),
  );

  Widget _rail(Workspace workspace, AgentStatus dot, TaskState? task) {
    final thread = _thread;
    final path = thread == null ? '${workspace.label} › channel' : '${workspace.label} › #${thread.id}';
    final word = _boardFailure != null
        ? 'board unavailable'
        : task == TaskState.failed
        ? 'failed'
        : dot.word;
    final said = thread == null
        ? '${workspace.label}, channel, $word'
        : '${workspace.label}, task ${thread.id}, ${thread.title}, $word, '
              '${taskHolder(widget.state, thread)}';
    return Padding(
      padding: const EdgeInsets.fromLTRB(AtSpace.edgeInput, 6, AtSpace.edgeInput, 0),
      child: Row(
        children: [
          SizedBox(
            width: 44,
            height: 44,
            child: Semantics(
              button: true,
              label: thread == null ? 'Back to Home' : 'Back to the channel',
              excludeSemantics: true,
              child: Pressable(
                onTap: () {
                  if (thread == null) {
                    widget.onBack();
                  } else {
                    _closeThread();
                  }
                },
                child: const Center(child: Glyph(GlyphShape.back, size: 20)),
              ),
            ),
          ),
          Expanded(
            // Decision Z, as zen's breadcrumb: a label, not a control; screen
            // readers get the switcher as its action.
            child: Semantics(
              button: true,
              label: 'Switch pane. Now on $said',
              excludeSemantics: true,
              onTap: openSwitcher,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      '// ${widget.state.host} [ ${widget.state.session} ]',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AtText.label.copyWith(color: AtColors.accText),
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        if (_boardFailure != null) const StatusDot(hollow: true) else _dot(dot, task: task),
                        const SizedBox(width: 7),
                        Expanded(
                          child: Text(
                            path,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AtText.mono.copyWith(fontSize: 12.5),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ),
          // Decision BD: the docked pane's control, as in zen's header.
          if (switcherDocked) switcherGlyph(),
          SizedBox(
            width: 44,
            height: 44,
            child: switch (widget.onSettings) {
              final open? => Semantics(
                button: true,
                label: 'Channel settings',
                excludeSemantics: true,
                child: Pressable(
                  onTap: open,
                  child: Center(child: Glyph(GlyphShape.settings, size: 18, color: AtColors.mu)),
                ),
              ),
              null => null,
            },
          ),
        ],
      ),
    );
  }

  static const _headShare = 0.55;

  /// Decision CC: toggles the thread head in place; keeps the log at its end
  /// if it was already there.
  void _toggleHead() {
    final end = atBottom;
    setState(() => _headOpen = !_headOpen);
    if (end) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) toBottom();
      });
    }
  }

  /// Decision CC: every thread's head rests folded to one line (dot, truncated
  /// title in title or body type by BV's rule, chevron). A tap unfolds the full
  /// title, description, terms and state line in place, capped at 55% height.
  Widget _threadHead(ChannelTask task) {
    final goal = _openGoal();
    final holder = taskHolder(widget.state, task);
    final word = goal == null ? taskWord(task.state) : goalWord(goal, taskWord);
    final line = '$word${holder.isEmpty ? '' : ' · $holder'}';
    final dot = _taskState(goal == null ? task.state : goalDotState(goal));
    final dotTask = goal == null ? task.state : goalDotState(goal);
    final terms = goal?.terms;
    final still = MediaQuery.disableAnimationsOf(context);
    final titleStyle = task.title.runes.length > titleMax ? AtText.body : AtText.title;
    final lineHeight = (titleStyle.fontSize ?? 16) * (titleStyle.height ?? 1.4);
    final dotTop = ((lineHeight - 8) / 2).clamp(0.0, 24.0);
    final chevTop = ((lineHeight - 16) / 2).clamp(0.0, 24.0);

    final foldRow = Semantics(
      button: true,
      expanded: _headOpen,
      label: '${task.title}, $line',
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: _toggleHead,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(
              crossAxisAlignment: _headOpen ? CrossAxisAlignment.start : CrossAxisAlignment.center,
              children: [
                Padding(
                  padding: EdgeInsets.only(top: _headOpen ? dotTop : 0),
                  child: _dot(dot, task: dotTask),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    task.title,
                    maxLines: _headOpen ? null : 1,
                    overflow: _headOpen ? null : TextOverflow.ellipsis,
                    style: titleStyle,
                  ),
                ),
                const SizedBox(width: 10),
                Padding(
                  padding: EdgeInsets.only(top: _headOpen ? chevTop : 0),
                  child: AnimatedRotation(
                    turns: _headOpen ? 0.5 : 0,
                    duration: still ? Duration.zero : AtMotion.tFade,
                    curve: AtMotion.easeOut,
                    child: Glyph(GlyphShape.chevronDown, size: 16, color: AtColors.mu),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );

    final stateRow = Row(
      children: [
        _dot(dot, task: dotTask),
        const SizedBox(width: 7),
        Flexible(
          child: Text(
            line,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: AtText.monoSmall.copyWith(color: AtColors.mu),
          ),
        ),
      ],
    );

    final hasBody = task.detail.isNotEmpty || terms != null;
    final details = AnimatedSize(
      duration: still ? Duration.zero : (_headOpen ? AtMotion.tEnter : AtMotion.tClose),
      curve: _headOpen ? AtMotion.easeOut : AtMotion.easeInOut,
      alignment: Alignment.topCenter,
      child: _headOpen
          ? Padding(
              padding: const EdgeInsets.fromLTRB(18, 0, 0, 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (task.detail.isNotEmpty) Text(task.detail, style: AtText.bodySoft),
                  if (terms != null)
                    Padding(
                      padding: EdgeInsets.only(top: task.detail.isNotEmpty ? 6 : 0),
                      child: Text(termsCaption(terms), style: AtText.label),
                    ),
                  Padding(
                    padding: EdgeInsets.only(top: hasBody ? 10 : 0),
                    child: stateRow,
                  ),
                ],
              ),
            )
          : const SizedBox(width: double.infinity),
    );

    final head = Container(
      decoration: BoxDecoration(
        border: Border(bottom: BorderSide(color: AtColors.line)),
      ),
      child: SingleChildScrollView(
        primary: false,
        padding: const EdgeInsets.symmetric(horizontal: AtSpace.space5),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [foldRow, details],
        ),
      ),
    );

    final open = widget.onGoalMenu;
    if (goal == null || open == null) return head;
    // Holding the goal's head opens its menu, as holding its line does (BY).
    return Semantics(
      onLongPressHint: 'the goal\'s menu',
      child: RawGestureDetector(
        gestures: {
          LongPressGestureRecognizer: GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
            () => LongPressGestureRecognizer(duration: AtMotion.tHold),
            (recognizer) => recognizer.onLongPress = () {
              unawaited(HapticFeedback.selectionClick());
              unawaited(_goalMenu(open, goal));
            },
          ),
        },
        child: head,
      ),
    );
  }

  /// Home's tiles at 40, needs you first, the lead marked by a 2px ink bar
  /// under its tile, never a word. A worker the lead just started takes AE's
  /// light (decision BG) on a cell around its tile, with a 1px ink edge.
  Widget _memberStrip(List<Pane> members) {
    final drop = _dropLevel();
    final shown = _goalThread ? _goalMembers(members) : members;
    return MeasureHeight(
      into: _stripBottom,
      child: DropPull(
        controller: _drop,
        enabled: drop != null && !_docksBeside(),
        child: Container(
          padding: EdgeInsets.fromLTRB(AtSpace.space5, 4, drop == null ? AtSpace.space5 : AtSpace.space2, 12),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: AtColors.line)),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Semantics(
                  container: true,
                  label: 'Members',
                  child: Wrap(spacing: 8, runSpacing: 8, children: [for (final pane in shown) _member(pane)]),
                ),
              ),
              if (drop != null && !_docksBeside())
                DropCount(controller: _drop, count: drop.count, needs: drop.needs, goals: drop.goals),
            ],
          ),
        ),
      ),
    );
  }

  /// On an expanded window the drop is a pane beside the log, always open,
  /// to the left of the switcher's (decision BD); otherwise [column] alone.
  Widget _dropBeside({
    required bool docked,
    required ({String level, String label, int count, int needs, bool goals, String? goal})? drop,
    required Widget column,
  }) {
    if (!docked || drop == null) return column;
    return Row(
      children: [
        Expanded(child: column),
        SizedBox(
          width: _dropPane,
          child: SafeArea(
            bottom: false,
            child: GoalDropLayer(
              controller: _drop,
              top: _stripBottom,
              level: drop.level,
              label: drop.label,
              rows: _dropRows(drop),
              onOpen: _openDrop,
              docked: true,
            ),
          ),
        ),
      ],
    );
  }

  static const _dropPane = 320.0;

  bool _docksBeside() {
    final size = MediaQuery.sizeOf(context);
    return atDocksBeside(size.width, size.height);
  }

  /// The agents a goal's thread holds in its strip: its lead and the holders
  /// of its tasks.
  List<Pane> _goalMembers(List<Pane> members) {
    final goal = _thread?.id;
    final named = <String>{
      for (final entry in _log(widget.state))
        if (entry is ChannelGoal && entry.id == goal)
          if (entry.lead case AgentAuthor(:final pane?)) pane,
      for (final entry in _log(widget.state))
        if (entry is ChannelTask && entry.goal == goal && !entry.isFinished)
          if (entry.holder case AgentAuthor(:final pane?)) pane,
    };
    return [for (final pane in members) if (named.contains(pane.id)) pane];
  }

  Widget _member(Pane pane) {
    Widget cell(double light) => Semantics(
      button: true,
      label:
          '${agentName(widget.state, pane)}${pane.member?.lead == true ? ', lead' : ''}, '
          '${(pane.shown ?? AgentStatus.idle).word}',
      excludeSemantics: true,
      child: Pressable(
        onTap: () => widget.onOpenAgent(pane),
        child: _Mark(
          pane: pane,
          size: 40,
          glyph: 20,
          corner: 12,
          lead: pane.member?.lead == true,
          barGap: 6,
          stale: !_live,
          light: light,
        ),
      ),
    );
    final at = joining(widget.state, pane.id);
    if (at == null) return cell(0);
    return LightOnce(key: ValueKey('join-${pane.id}-${at.millisecondsSinceEpoch}'), builder: cell);
  }

  /// The log's rows as last built, and what they were built from: typing
  /// repaints the screen on every key, and an unchanged log is handed back as
  /// is, so its rows are neither laid out nor their markdown parsed again.
  ({_Reads reads, ChannelTask? thread, int? divider, _Rows rows})? _built;

  /// Where the divider and the hold Next named sit among the rows of the log
  /// as last built, for a jump to a row that is not laid out yet.
  _Rows? _rows;

  /// The center of the log's scroll view.
  final _center = UniqueKey();

  Widget _logView(Workspace workspace, List<Pane> members) {
    final rows = _column(workspace);
    return Listener(
      onPointerDown: (_) => setAttach(false),
      child: withNewBelow(
        followed(
          SelectionArea(
            child: MentionOpener(
              open: _openMention,
              child: LazyLog(
                controller: log,
                padding: EdgeInsets.fromLTRB(AtSpace.space5, _thread == null ? 2 : AtSpace.space4, AtSpace.space5, 20),
                count: rows.length,
                center: rows.split,
                centerKey: _center,
                above: rows.above,
                rowAt: (i) => rows[i],
                indexOf: (key) => rows.keyed[key],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// An `@name` tapped in the log opens that agent's terminal as its tile in
  /// the strip does; a pane the fleet no longer holds opens nothing.
  void _openMention(String paneId) {
    final pane = widget.state.paneById(paneId);
    if (pane != null) widget.onOpenAgent(pane);
  }

  ChannelLog? get _channelLog {
    final id = widget.state.channelOf(widget.workspaceId)?.id;
    return id == null ? null : widget.state.channelById(id);
  }

  /// The top of the channel's log (decision BN): where the channel starts once
  /// that is held, or why the page before did not come. While it comes the
  /// slot is empty.
  Widget? _olderLine(List<ChannelEntry> entries) {
    final log = _channelLog;
    if (log == null || entries.isEmpty) return null;
    final style = AtText.monoSmall.copyWith(color: AtColors.mu);
    if (log.olderFailure != null) {
      return Padding(
        padding: const EdgeInsets.only(top: 11),
        child: Row(
          children: [
            Flexible(child: Text("earlier messages didn't load · ", style: style)),
            const SizedBox(width: 8),
            AtButton(
              label: 'retry',
              small: true,
              expand: false,
              look: ButtonLook.ghost,
              onPressed: widget.onRetryOlder,
            ),
          ],
        ),
      );
    }
    if (!log.start) return null;
    return Padding(
      padding: const EdgeInsets.only(top: 11),
      child: Text('the channel starts here · ${dayMonth(entries.first.at)}', style: style),
    );
  }

  /// What names an entry across rebuilds, pages and visits: the board's id, or
  /// the time of a line that has none.
  static String _anchorOf(ChannelEntry entry) => switch (entry) {
        ChannelMessage(:final id) => 'message $id',
        ChannelTask(:final id) => 'task $id',
        ChannelGoal(:final id) => 'goal $id',
        ChannelHost(:final at) => 'host $at',
        ChannelUnknown(:final at) => 'unknown $at',
      };

  _Rows _column(Workspace workspace) {
    final entries = _entries(widget.state);
    final divider = _divider(entries);
    final reads = _Reads(widget.state, _channelLog);
    final built = _built;
    if (built != null && built.reads.same(reads) && identical(built.thread, _thread) && built.divider == divider) {
      return _rows = built.rows;
    }
    int find(String? anchor) => anchor == null ? -1 : entries.indexWhere((e) => _anchorOf(e) == anchor);
    var first = find(centerAnchor);
    if (first < 0 && centerAnchor == null) first = find(savedAnchor);
    if (first < 0) first = math.max(0, entries.length - logTail);
    centerAnchor = entries.isEmpty ? null : _anchorOf(entries[first]);
    final rows = _logChildren(
      workspace,
      entries,
      divider: divider,
      center: first,
      olderLine: _thread == null ? _olderLine(entries) : null,
    );
    _built = (reads: reads, thread: _thread, divider: divider, rows: rows);
    return _rows = rows;
  }

  /// The log, oldest first: an agent's consecutive messages under one mark;
  /// your messages as the ink block; a task's line — and its hold — in place;
  /// what the host did in quiet mono.
  _Rows _logChildren(
    Workspace workspace,
    List<ChannelEntry> entries, {
    required int center,
    int? divider,
    Widget? olderLine,
    bool drawPosts = true,
  }) {
    final out = <Widget Function()>[if (olderLine != null) () => olderLine];
    final goal = drawPosts ? _openGoal() : null;
    // A goal that rests draws one line while it works, and keeps the rest
    // behind `details` (decision BY): what you said and what asks you stay out.
    if (goal != null && goalRests(goal) && !(goal.state == TaskState.done && goal.receipt == null)) {
      final folded = [
        for (final entry in entries)
          if ((entry is ChannelMessage && entry.by is! YouAuthor) || entry is ChannelHost) entry,
      ];
      final kept = {for (final entry in folded) entry};
      entries = [for (final entry in entries) if (!kept.contains(entry)) entry];
      center = 0;
      divider = null;
      out.addAll(_resting(workspace, goal, folded));
    }
    var split = center == 0 ? 0 : -1;
    int? dividerAt;
    int? holdAt;
    ({int row, GlobalKey key})? question;
    final keyed = <Key, int>{};
    // The goal's one hard-line question, asked now, draws where it was asked:
    // in time order with the messages. A lead that stopped at a hard line
    // itself holds the goal, not a task (decision BX); a member's question
    // stands in place of its hold. With no time (`at` 0) the lead's stands
    // under the goal's own rows and a member's at its task's line.
    final ask = goal?.hardline;
    ({String id, Author? holder, Key key})? asking;
    if (_goalThread && goal != null && ask != null && !ask.parked) {
      if (ask.task == goal.id) {
        asking = (
          id: goal.id,
          holder: goal.hold?.by ?? goal.lead,
          key: goal.id == widget.focusTask ? _holdKey : ValueKey('hold-${goal.id}'),
        );
      } else {
        for (final entry in entries) {
          if (entry is ChannelTask && entry.id == ask.task && entry.hold != null) {
            asking = (id: entry.id, holder: entry.hold?.by ?? entry.holder, key: _holdKeyOf(entry));
            break;
          }
        }
      }
    }
    final timed = ask != null && ask.at > 0;
    void addQuestion() {
      final open = goal;
      final drawn = asking;
      if (open == null || ask == null || drawn == null) return;
      if (drawn.id == widget.focusTask) holdAt = out.length;
      keyed[drawn.key] = out.length;
      question = (row: out.length, key: _questionKey);
      out.add(() => _hardLine(open, ask, holder: drawn.holder, key: drawn.key));
    }

    var questionDrawn = asking == null;
    if (!timed && asking != null && asking.id == goal?.id) {
      addQuestion();
      questionDrawn = true;
    }
    void addHold(ChannelTask task, Hold drawn) {
      if (task.id == widget.focusTask) holdAt = out.length;
      keyed[_holdKeyOf(task)] = out.length;
      out.add(() => _holdBlock(task, drawn));
    }

    var runPane = '';
    var run = <ChannelMessage>[];
    // Host lines in a row: two or more fold into one `N updates` line.
    var said = <String>[];
    int? saidAt;
    _idChars = entries.fold(3, (most, e) => switch (e) {
      ChannelGoal(:final id) || ChannelTask(:final id) => math.max(most, id.length + 1),
      _ => most,
    });
    // A hold is the record of one ask: the first line that carries it draws it.
    final holds = <String>{};
    final ended = {
      for (final entry in entries)
        if (entry case ChannelHost(did: HostEnded(:final worker, :final name))) worker: name,
    };

    final asks = goal != null && readBackWaits(goal) ? goal.readback?.id : null;
    void flushRun() {
      if (run.isEmpty) return;
      final pane = runPane;
      final messages = run;
      out.add(() => _run(pane, messages));
      if (asks != null && goal != null && messages.any((message) => message.id == asks)) {
        out.add(() => ReadBackAnswers(onAgree: _live ? () => _agree(goal, asks) : null, onChange: _focus.requestFocus));
      }
      run = <ChannelMessage>[];
      runPane = '';
    }

    void flushSaid() {
      if (said.isEmpty) return;
      final lines = said;
      final at = saidAt;
      said = <String>[];
      saidAt = null;
      out.add(lines.length == 1 ? () => _hostLine(lines.single) : () => _hostFold(lines, at));
    }

    void flush() {
      flushRun();
      flushSaid();
    }

    // A run is one author's consecutive messages: a member by its pane, an
    // author the fleet does not hold by its own board name (decision BH).
    void addRun(ChannelMessage message) {
      final key = switch (message.by) {
        AgentAuthor(:final pane, :final profile) => pane ?? 'agent:$profile',
        SomeoneAuthor(:final handle) => 'someone:$handle',
        YouAuthor() => '',
      };
      if (run.isNotEmpty && runPane == key) {
        run.add(message);
      } else {
        flush();
        runPane = key;
        run = [message];
      }
    }

    for (final (i, entry) in entries.indexed) {
      if (timed && !questionDrawn && entry is! ChannelUnknown && entry.at > ask.at) {
        flush();
        addQuestion();
        questionDrawn = true;
      }
      // The run in progress, if one reaches across the page, goes below the
      // center whole.
      if (i == center && split < 0) split = out.length;
      if (i == divider) {
        flush();
        dividerAt = out.length;
        final from = _thread == null ? _channelFrom : _threadFrom;
        out.add(() => SinceLine(
              key: _sinceKey,
              ago: from == null ? null : sinceLabel(DateTime.now().difference(from)),
            ));
      }
      switch (entry) {
        case ChannelMessage(:final by, :final thread):
          switch (by) {
            case YouAuthor():
              flush();
              out.add(() => _you(id: entry.id, at: entry.at, text: entry.text, media: entry.media, answered: _answered(entries, thread)));
            case AgentAuthor() || SomeoneAuthor():
              addRun(entry);
          }
        case ChannelTask(:final hold):
          flush();
          final drawn = hold != null && holds.add(entry.id) ? hold : null;
          // A goal's chat draws no task line: the tasks live in the strip's
          // drop (decision 72). A question held for you still stands here.
          if (_goalThread) {
            // The goal's one hard-line question has answers of its own (decision
            // BX); parked, it is not drawn until the check-back time.
            if (drawn != null && ask != null && ask.task == entry.id) {
              if (!ask.parked && !timed) {
                addQuestion();
                questionDrawn = true;
              }
              break;
            }
            if (drawn != null) addHold(entry, drawn);
            break;
          }
          // Unanswered, the question sits under its line; answered, it stands
          // in the line's place as the record of the ask, and the task's own
          // line comes back done, with what it left, when it finished.
          if (hold != null && !hold.answered) {
            out.add(() => _task(entry, entries));
            if (drawn != null) addHold(entry, drawn);
          } else {
            if (drawn != null) addHold(entry, drawn);
            if (hold == null || entry.state == TaskState.done || entry.state == TaskState.failed) {
              out.add(() => _task(entry, entries));
              // A failed task puts the board's reason where a done one leaves
              // its result (decision BH); a canceled one draws neither.
              if (entry.result case final result? when result.isNotEmpty) {
                if (entry.state == TaskState.done) out.add(() => _resultLine('result', entry.id, result));
                if (entry.state == TaskState.failed) out.add(() => _resultLine('reason', entry.id, result));
              }
            }
          }
        case ChannelGoal():
          flush();
          out.add(() => _you(id: entry.id, at: entry.at, text: entry.text, media: entry.media, answered: false));
          if (entry.terms case final terms?) out.add(() => TermsCaption(terms: terms));
          out.add(() => _goalLine(entry));
          if (entry.stalled) out.add(() => _resultLine('reason', entry.id, stalledLine(goalHolder(widget.state, entry))));
          if (goalResult(entry) case final result?) {
            out.add(() => _resultLine(entry.state == TaskState.failed ? 'reason' : 'result', entry.id, result));
          }
          if (goalSaid(entry) case final line?) said.add(line);
        case ChannelUnknown():
          break;
        case ChannelHost(:final did):
          flushRun();
          final line = switch (did) {
            HostStarted(:final lead, :final workers) =>
              '${_paneName(lead, ended)} started ${[for (final id in workers) _paneName(id, ended)].join(' · ')}',
            HostEnded(:final lead, :final name) => '$name ended · ${_paneName(lead, ended)} has its work',
          };
          said.add(line);
          saidAt = entry.at;
      }
    }
    flush();
    if (timed && !questionDrawn) addQuestion();
    if (split < 0) split = out.length;
    for (final post in drawPosts ? _posts(widget.state) : const <PendingPost>[]) {
      out.add(() => _pending(post));
    }
    return _Rows(out, split: split, above: center, dividerAt: dividerAt, holdAt: holdAt, keyed: keyed, question: question);
  }

  /// What the host did, in quiet mono.
  static Widget _hostLine(String line) => Padding(
    padding: const EdgeInsets.only(top: 11),
    child: Text(line, style: AtText.monoSmall.copyWith(color: AtColors.mu)),
  );

  /// A reply in a thread whose task's hold is lifted says `answered`, as the
  /// board and the design draw it.
  bool _answered(List<ChannelEntry> entries, String? thread) {
    if (thread == null) return false;
    for (final entry in entries) {
      if (entry is ChannelTask && entry.id == thread) return entry.hold?.answered ?? false;
    }
    return false;
  }

  /// A pane's name as the strip draws it; a worker the host ended has no pane
  /// left, so its ended line's name stands in (decision BM).
  String _paneName(String pane, Map<String, String> ended) {
    final held = widget.state.paneById(pane);
    return held == null ? ended[pane] ?? pane : agentName(widget.state, held);
  }

  Widget _run(String pane, List<ChannelMessage> messages) {
    final by = messages.first.by;
    final held = widget.state.paneById(pane);
    final name = authorName(widget.state, by);
    final time = _at(messages.first.at);
    final label = Text(
      '$name · $time',
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: AtText.label.copyWith(color: AtColors.mu, letterSpacing: 0.02 * AtType.textLabel),
    );
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: _Pressing(
        builder: (down, press) {
          final VoidCallback? open = held == null ? null : () => widget.onOpenAgent(held);
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (held != null && open != null)
                _RunTile(
                  name: name,
                  down: down,
                  press: press,
                  onTap: open,
                  child: _Mark(pane: held, size: 32, glyph: 18, corner: 8, lead: held.member?.lead == true, barGap: 5, stale: !_live),
                )
              else ...[
                _AwayMark(name: name, size: 32, glyph: 18),
                const SizedBox(width: AtSpace.space3),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (open == null)
                      label
                    else
                      ExcludeSemantics(
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTapDown: (_) => press(true),
                          onTapUp: (_) => press(false),
                          onTapCancel: () => press(false),
                          onTap: open,
                          child: label,
                        ),
                      ),
                    const SizedBox(height: 3),
                    for (final (i, message) in messages.indexed)
                      Padding(
                        padding: EdgeInsets.only(top: i == 0 ? 0 : 8),
                        child: _body(message),
                      ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _body(ChannelMessage message) {
    final text = channelText(widget.state, message.text);
    final marked = channelMarkup(widget.state, message.text);
    final named = mentionMarkPattern.hasMatch(marked);
    // An agent's reply draws its media under its text, as zen's does (BI).
    final reply = message.by is AgentAuthor;
    // In a goal's thread, the goal's own replies need no `#`: only a reply in
    // one of its tasks' threads says which (decision BO).
    final ref = _goalThread && message.thread == _thread?.id ? null : message.thread;
    // A message that names a held member keeps its words as they are drawn, so
    // each `@name` is its own `Open <name>` button for a screen reader.
    return Semantics(
      container: named,
      label: named ? (ref == null ? null : '#$ref') : '${ref == null ? '' : '#$ref '}${text.isEmpty ? 'attached media' : text}',
      excludeSemantics: !named,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (message.media.isNotEmpty && !reply) MessageMedia(media: message.media),
          if (message.media.isNotEmpty && !reply && text.isNotEmpty) const SizedBox(height: 10),
          if (text.isNotEmpty)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (ref != null)
                  Text(
                    '#$ref ',
                    style: AtText.mono.copyWith(fontSize: AtType.textBody * 0.85, color: AtColors.mu),
                  ),
                Flexible(child: MarkdownView(marked)),
              ],
            ),
          if (message.media.isNotEmpty && reply) ReplyMedia(media: message.media, hasText: text.isNotEmpty),
        ],
      ),
    );
  }

  /// Your message, or the one that opened a goal (decision BO): zen's block.
  Widget _you({
    required String id,
    required int at,
    required String text,
    required List<Media> media,
    required bool answered,
  }) {
    return YouBlock(
      label: youLabel(context, at: at, answered: answered),
      text: channelMarkup(widget.state, text),
      media: media,
      outlined: false,
    );
  }

  /// A post the board does not show yet: zen's block, ink from the tap while
  /// it is on its way (decision 75); a failed or unconfirmed one is outlined
  /// and says so, and the whole block sends it again (decision BH).
  Widget _pending(PendingPost post) {
    final failed = post.delivery == Delivery.failed;
    final retry = failed || post.delivery == Delivery.unconfirmed;
    final sending = post.delivery == Delivery.sending;
    final sentAt = _arriving[post.request];
    final arriving = sentAt != null && _fresh(sentAt);
    Widget draw() {
      final uploading = post.media.isNotEmpty && post.uploaded < 1;
      final stuck = sending && _slow.stuck(post.request, post.at) && !uploading;
      final actions = retry || stuck
          ? SendActions(again: () => widget.onRetryPost(post), delete: () => widget.onDeletePost(post))
          : null;
      void options() {
        if (actions != null) unawaited(openSendOptions(context, actions));
      }

      final label = switch (post.delivery) {
        Delivery.failed => switch (post.reason) {
            final reason? => 'you · not sent · $reason · tap to resend',
            null => 'you · not sent · tap to resend',
          },
        Delivery.sending => sendingLabel(
            context,
            at: post.at,
            slow: _slow.slow(post.request, post.at),
            stuck: stuck,
            uploading: uploading,
            uploaded: post.uploaded,
          ),
        Delivery.unconfirmed => 'you · not confirmed · tap to resend',
        Delivery.checking => 'you · sending …',
      };
      return YouBlock(
        label: label,
        text: channelMarkup(widget.state, post.text),
        media: [for (final item in post.media) item.media],
        outlined: !sending,
        onTap: retry ? () => widget.onRetryPost(post) : (stuck ? options : null),
        onLongPress: retry ? options : null,
        actions: actions,
        inkFrom: sending && arriving ? label : null,
        onArrived: arriving ? () => _arriving.remove(post.request) : null,
      );
    }

    Widget captioned() {
      final block = draw();
      final terms = post.terms;
      if (terms == null) return block;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [block, TermsCaption(terms: terms)],
      );
    }

    if (sending) return ListenableBuilder(listenable: _slow, builder: (_, _) => captioned());
    final block = captioned();
    if (!retry) return block;
    return Semantics(button: true, label: failed ? 'Not sent, send again' : null, child: block);
  }

  /// A task: its number, its title cut before the state, and the state with
  /// its holder in one right column every row ends on. Tapped, it opens its
  /// thread.
  Widget _task(ChannelTask task, List<ChannelEntry> log) {
    final holder = taskHolder(widget.state, task);
    final line = '${taskWord(task.state)}${holder.isEmpty ? '' : ' · $holder'}';
    final fresh = _thread == null ? _newIn(log, task.id) : 0;
    return _row(
      id: task.id,
      middle: task.title,
      fresh: fresh,
      state: task.state,
      line: line,
      label: '#${task.id} ${task.title}, $line${fresh > 0 ? ', $fresh new replies' : ''}',
      onTap: () => _openThread(task),
    );
  }

  /// The goal whose thread is open, as the log has it now.
  ChannelGoal? _openGoal() {
    final thread = _thread;
    if (thread == null || !_goalThread) return null;
    for (final entry in _log(widget.state)) {
      if (entry is ChannelGoal && entry.id == thread.id) return entry;
    }
    return null;
  }

  /// Looks right to [readback] (decision BX): a reply in the goal's thread
  /// that names it.
  void _agree(ChannelGoal goal, String readback) {
    final sent = widget.onPost('Looks right', thread: goal.id, agrees: readback);
    if (!sent) setState(() => _unsent = true);
  }

  /// A fold of this screen opened or shut: the rows are built again.
  void _toggle(String key) => setState(() {
        if (!_unfolded.remove(key)) _unfolded.add(key);
        _built = null;
      });

  /// What a resting goal's thread starts with: its line (or its receipt),
  /// then `details` with the agreed read-back and [folded] under it.
  List<Widget Function()> _resting(Workspace workspace, ChannelGoal goal, List<ChannelEntry> folded) {
    final lead = goalHolder(widget.state, goal);
    final leadPane = switch (goal.lead) {
      AgentAuthor(:final pane?) => widget.state.paneById(pane),
      _ => null,
    };
    final terms = goal.terms;
    final rows = <Widget Function()>[];
    if (goal.state == TaskState.done) {
      final url = goal.receipt?.pr?.url;
      rows.add(() => ReceiptCard(
            goal: goal,
            onOpenPr: url == null ? null : () => unawaited(launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication)),
          ));
    } else if (goal.stalled) {
      rows.add(() => RestLine(
            text: '${stalledLine(lead)}.',
            onTerminal: leadPane == null ? null : () => widget.onOpenAgent(leadPane),
          ));
    } else if (goal.state != TaskState.blocked && terms != null) {
      final waits = parkedLine(goal);
      rows.add(() => RestLine(text: restLine(terms), note: waits));
    }
    final details = 'details:${goal.id}';
    final open = _unfolded.contains(details);
    rows.add(() => CalmFold(
          key: ValueKey(details),
          open: open,
          label: 'details',
          onTap: () => _toggle(details),
          child: Lbl('details'),
        ));
    if (!open) return rows;
    final readback = goal.readback?.id;
    final said = [
      for (final entry in folded)
        if (entry case ChannelMessage(:final id, :final text) when id == readback) text,
    ].firstOrNull;
    if (said != null) {
      final key = 'rb:${goal.id}';
      rows.add(() => AgreedReadBack(
            key: ValueKey(key),
            goal: goal,
            text: said,
            open: _unfolded.contains(key),
            onTap: () => _toggle(key),
          ));
    }
    final rest = [for (final entry in folded) if (!(entry is ChannelMessage && entry.id == readback)) entry];
    if (rest.isNotEmpty) rows.addAll(_logChildren(workspace, rest, center: 0, drawPosts: false)._rows);
    return rows;
  }

  /// A goal (decision BO): the task line's grid, with what it holds in the
  /// middle and its lead where a task names its holder. Tapped, it opens the
  /// goal's thread.
  Widget _goalLine(ChannelGoal goal) {
    final holder = goalHolder(widget.state, goal);
    final word = goalWord(goal, taskWord);
    final tasks = goalTasks(goal.tasks);
    // The goal's own thread, never its tasks' (decision BR): the channel's
    // entries leave its replies out, so the whole log is counted.
    final fresh = _thread == null ? _newIn(_log(widget.state), goal.id) : 0;
    return _row(
      id: goal.id,
      middle: tasks,
      fresh: fresh,
      state: goalDotState(goal),
      line: '$word${holder.isEmpty ? '' : ' · $holder'}',
      label:
          'goal ${goal.id}, ${tasks.isEmpty ? '0 tasks' : tasks}, $word${holder.isEmpty ? '' : ', $holder'}'
          '${fresh > 0 ? ', $fresh new replies' : ''}',
      onTap: () => _openThread(goalHead(widget.state, goal), goal: true),
      onHold: switch (widget.onGoalMenu) {
        final open? => () => unawaited(_goalMenu(open, goal)),
        _ => null,
      },
      refill: goal.closed is GoalClosedByYou,
      focus: _goalFocus.putIfAbsent(goal.id, () => FocusNode(debugLabel: 'goal ${goal.id}')),
    );
  }

  /// Each goal line's focus, which its menu hands back when it closes.
  final _goalFocus = <String, FocusNode>{};

  Future<void> _goalMenu(FutureOr<void> Function(ChannelGoal) open, ChannelGoal goal) async {
    await open(goal);
    if (mounted) _goalFocus[goal.id]?.requestFocus();
  }

  /// A log line's press: a tap, and with [onHold] the app's hold for more
  /// about a row (a goal's menu, drawn with Home's ring), which a screen
  /// reader long-presses and a keyboard opens with the context-menu key.
  Widget _press({
    required String label,
    required VoidCallback onTap,
    VoidCallback? onHold,
    FocusNode? focus,
    required Widget child,
  }) {
    if (onHold != null) {
      return HoldName(label: label, onTap: onTap, onOpen: onHold, ring: true, focusNode: focus, child: child);
    }
    return Semantics(
      button: true,
      label: label,
      excludeSemantics: true,
      child: Pressable(onTap: onTap, child: child),
    );
  }

  Widget _row({
    required String id,
    required String middle,
    int fresh = 0,
    required TaskState state,
    required String line,
    required String label,
    required VoidCallback onTap,
    VoidCallback? onHold,
    FocusNode? focus,
    bool? refill,
  }) {
    final dot = _taskState(state);
    final stateRow = Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        _dot(dot, task: state),
        const SizedBox(width: 6),
        Flexible(
          child: Text(
            line,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.right,
            style: AtText.label.copyWith(color: AtColors.mu),
          ),
        ),
      ],
    );
    // Only your own close refills the line out of a blur; the board's output lands still.
    final stateCell = refill == null ? stateRow : BlurOnChange(key: ValueKey(id), value: refill, child: stateRow);
    final title = Text(
      middle,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: AtText.mono.copyWith(fontSize: 12, color: AtColors.inkSoft),
    );
    return SelectionContainer.disabled(
      child: _press(
        label: label,
        onTap: onTap,
        onHold: onHold,
        focus: focus,
        child: DecoratedBox(
          decoration: BoxDecoration(
            border: Border(top: BorderSide(color: AtColors.line)),
          ),
          child: Container(
            constraints: const BoxConstraints(minHeight: 44),
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Row(
              children: [
                SizedBox(
                  width: _idChars * AtType.textMono * 0.6,
                  child: Text('#$id', style: AtText.mono.copyWith(fontSize: 12, color: AtColors.mu)),
                ),
                const SizedBox(width: 8),
                Expanded(
                  // Decision BK: the count takes the room the title can spare,
                  // so the title is cut first and no other row moves.
                  child: fresh == 0
                      ? title
                      : Row(
                          crossAxisAlignment: CrossAxisAlignment.baseline,
                          textBaseline: TextBaseline.alphabetic,
                          children: [
                            Flexible(child: title),
                            const SizedBox(width: 8),
                            Lbl('$fresh new'),
                          ],
                        ),
                ),
                const SizedBox(width: 8),
                SizedBox(width: 132, child: stateCell),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// The dot a task's state wears, as the member strip wears an agent's, and
  /// red for a failed task (decision BH: a failure is not a task at rest).
  static AgentStatus _taskState(TaskState state) => switch (state) {
    TaskState.blocked => AgentStatus.blocked,
    TaskState.working => AgentStatus.working,
    TaskState.done => AgentStatus.done,
    TaskState.waiting || TaskState.ready || TaskState.failed || TaskState.canceled => AgentStatus.idle,
  };

  static Widget _dot(AgentStatus look, {TaskState? task}) => StatusDot(
    blocked: look == AgentStatus.blocked,
    color: task == TaskState.failed
        ? AtColors.stFailed
        : switch (look) {
            AgentStatus.working => AtColors.stWorking,
            AgentStatus.done => AtColors.stDone,
            _ => AtColors.stIdle,
          },
  );

  /// What a finished goal or task left, under its line: the verb in the tool
  /// line's column and the value beside it, one muted line that unfolds on a
  /// tap (decision 73). A failed one puts the board's reason there instead,
  /// under `reason` (decision BH).
  Widget _resultLine(String verb, String id, String result) {
    final key = '$verb:$id';
    return QuietResult(
      key: ValueKey(key),
      verb: verb,
      text: result,
      open: _unfolded.contains(key),
      onChanged: (open) => open ? _unfolded.add(key) : _unfolded.remove(key),
    );
  }

  /// Host lines folded to one `N updates · 10:41` line (decision 73).
  Widget _hostFold(List<String> lines, int? at) {
    final key = 's:${lines.first}';
    return HostFold(
      key: ValueKey(key),
      lines: lines,
      at: at,
      open: _unfolded.contains(key),
      onChanged: (open) => open ? _unfolded.add(key) : _unfolded.remove(key),
    );
  }

  /// The folds you opened, kept while their rows are built again.
  final _unfolded = <String>{};

  /// The number column's width in characters: `#3073` must not wrap or move
  /// the rows around it.
  int _idChars = 3;

  /// A thread opens at its own divider when it took replies since you last
  /// opened it (decision BK), and its task line's count clears.
  void _openThread(ChannelTask task, {bool goal = false}) {
    remember();
    switchLog();
    final since = _opened[task.id] ?? widget.readAt?.call(task.id) ?? _left;
    final seen = _seenUntil();
    if (seen != null) _opened[task.id] = seen;
    _drop.snapClosed();
    setState(() {
      // A task opened from a goal's thread returns to it.
      _parent = _goalThread && !goal ? _thread : null;
      _thread = task;
      _headOpen = false;
      _goalThread = goal;
      _turn++;
      _turnFrom = 16;
      _threadFrom = since;
      _reply = null;
    });
    setAttach(false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // Next or a notification named a hold in this goal: the thread opens
      // on it, as the channel does.
      if (_seekHold) {
        if (_rows?.holdAt != null) {
          _toHold();
          return;
        }
        _seekHold = false;
      }
      // A goal's question, asked now, is the one row that needs you: the
      // thread opens on it, with `new below ↓` for what is under it.
      if (_openOnQuestion()) return;
      if (_divider(_entries(widget.state)) != null) {
        _openAtDivider();
        return;
      }
      _threadFrom = null;
      restoreScroll();
    });
  }

  /// The hold under its task's line: who needs you, the question, and — until
  /// it is answered — Resume and Reply. Answered, it stays as the record.
  /// Keyed by its task, so answering it (which moves it up into its line's
  /// place) folds its buttons shut rather than building a new block; the
  /// key Next opened the channel on is [_holdKey] ([ChannelScreen.focusTask]).
  Key _holdKeyOf(ChannelTask task) => task.id == widget.focusTask ? _holdKey : ValueKey('hold-${task.id}');

  Widget _holdBlock(ChannelTask task, Hold hold) => KeyedSubtree(
        key: _holdKeyOf(task),
        child: _hold(task, hold),
      );

  Widget _hold(ChannelTask task, Hold hold) {
    final name = authorName(widget.state, hold.by);
    final (held, logo) = switch (hold.by) {
      AgentAuthor(:final pane, :final profile) => (pane == null ? null : widget.state.paneById(pane), profile),
      _ => (null, name),
    };
    final answered = hold.answered;
    return Padding(
      padding: const EdgeInsets.fromLTRB(0, 10, 0, 12),
      child: Semantics(
        container: true,
        label: '$name needs you on #${task.id}',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: AtColors.need,
                    border: Border.all(color: AtColors.needInk),
                  ),
                  child: Center(child: AgentLogo(held?.agent?.harness.name ?? logo, size: 18, color: AtColors.needInk)),
                ),
                const SizedBox(width: 10),
                Flexible(
                  child: Text(
                    '$name needs you',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AtText.mono.copyWith(color: AtColors.ink),
                  ),
                ),
                Text(' · #${task.id}', style: AtText.label.copyWith(color: AtColors.mu)),
                const Spacer(),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: InlineText(style: AtText.question, runs: linkRuns(channelMarkup(widget.state, hold.text))),
            ),
            FoldSlot(
              key: ValueKey('hold-acts-${task.id}'),
              grow: false,
              row: answered
                  ? null
                  : SelectionContainer.disabled(
                      child: Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: Row(
                          children: [
                            AtButton(
                              label: 'Resume',
                              look: ButtonLook.ghost,
                              small: true,
                              expand: false,
                              onPressed: _live ? () => _resume(task) : null,
                            ),
                            const SizedBox(width: 8),
                            AtButton(label: 'Reply', small: true, expand: false, onPressed: () => _startReply(task)),
                          ],
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }

  /// The goal's hard-line question (design `stop`): Deny and Allow once. One
  /// answer is sent once; the host lifts the hold and the question goes.
  Widget _hardLine(ChannelGoal goal, HardLineAsk ask, {required Author? holder, required Key key}) {
    final name = holder == null ? 'an agent' : authorName(widget.state, holder);
    final logo = switch (holder) {
      AgentAuthor(:final pane, :final profile) => (pane == null ? null : widget.state.paneById(pane))?.agent?.harness.name ?? profile,
      _ => name,
    };
    final send = widget.onHardLine;
    final open = send != null && _live && !_answeredHardLines.contains(ask.task);
    void answer(HardLineAnswer answer) {
      if (send == null || !send(ask.task, answer)) return;
      setState(() {
        _answeredHardLines.add(ask.task);
        _built = null;
      });
    }

    return KeyedSubtree(
      key: key,
      child: HardLineQuestion(
        key: _questionKey,
        name: name,
        logo: logo,
        words: ask.words,
        held: heldFor(goal),
        onDeny: open ? () => answer(HardLineAnswer.deny) : null,
        onAllowOnce: open ? () => answer(HardLineAnswer.allowOnce) : null,
        goal: goal.id,
        kind: ask.kind,
        onWiden: open ? () => answer(HardLineAnswer.widen) : null,
      ),
    );
  }

  void _resume(ChannelTask task) {
    if (!widget.onResume(task.id)) return;
    setState(_dropCatchUp);
  }

  void _startReply(ChannelTask task) {
    setState(() => _reply = task);
    _focus.requestFocus();
  }

  Widget _foot(Workspace workspace) {
    final mention = _mention;
    return Container(
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: AtColors.line)),
      ),
      padding: EdgeInsets.only(bottom: bottomGap(context)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Keyed, as zen's foot is: a line coming or going above the box
          // must not rebuild the box, or the keyboard loses what it was composing.
          // Decision AN: while devbox is away the connection line takes the
          // place above the box; the board's own line waits behind it.
          if (connectionLineFor(widget.state, _beat, widget.onRetry) case final line?)
            KeyedSubtree(key: const ValueKey('line'), child: line),
          // Decision BH: the board is away. AN's line above the box, holding
          // the host's reason; the log and the draft stay as they are.
          FoldSlot(
            key: const ValueKey('board'),
            grow: false,
            row: switch (_boardFailure) {
              final reason? when !_beat.showing(widget.state.connection) => Padding(
                padding: const EdgeInsets.fromLTRB(AtSpace.edgeInput, 6, AtSpace.edgeInput, 0),
                child: BoardLine(reason: reason, onRetry: widget.onWatch),
              ),
              _ => null,
            },
          ),
          _notes(),
          FoldSlot(
            key: const ValueKey('terms'),
            row: _thread == null && _reply == null && _composer.text.trim().isNotEmpty
                ? Padding(
                    padding: const EdgeInsets.fromLTRB(AtSpace.edgeInput, 6, AtSpace.edgeInput, 0),
                    child: TermsLine(choice: widget.terms, onChanged: (choice) => widget.onTerms?.call(choice)),
                  )
                : null,
          ),
          // The @ list sits right above the box, where zen draws its slash list.
          if (mention != null)
            RiseIn(
              key: const ValueKey('mention'),
              child: MentionList(
                state: widget.state,
                rows: mention.rows,
                query: mention.query,
                selected: _mentionSel.clamp(0, mention.rows.length - 1),
                onPick: _pickMention,
                stale: !_live,
              ),
            ),
          _input(workspace),
        ],
      ),
    );
  }

  /// What stands above the box: the reply context, the attached strip and the
  /// one-line notes.
  Widget _notes() {
    final reply = _reply;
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
                        Expanded(
                          child: Text(
                            'reply · #${reply.id} ${taskHolder(widget.state, reply)}'.trim(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AtText.label.copyWith(color: AtColors.mu),
                          ),
                        ),
                        Semantics(
                          button: true,
                          label: 'Close the reply context',
                          excludeSemantics: true,
                          child: SizedBox(
                            width: AtSizes.hit,
                            height: AtSizes.hit,
                            child: Pressable(
                              onTap: () => setState(() => _reply = null),
                              child: Center(child: Glyph(GlyphShape.close, size: 14, color: AtColors.mu)),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
          ),
          if (attached.isNotEmpty) AttachedStrip(media: attached, onRemove: unattach, onAdd: openAttach),
          if (fileNote case final note?)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: BlurIn(
                key: ValueKey(note),
                child: FileNote(text: note),
              ),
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

  Widget _input(Workspace workspace) {
    final reply = _reply;
    final thread = _thread;
    return Padding(
      key: const ValueKey('input'),
      padding: const EdgeInsets.fromLTRB(AtSpace.edgeInput, 10, AtSpace.edgeInput, 0),
      child: Semantics(
        container: true,
        label: switch (thread) {
          final held? => 'Reply in #${held.id}',
          null => reply == null ? 'Message ${workspace.label}' : 'Reply in #${reply.id}',
        },
        // Nothing on screen hints at the swipes; screen readers get them as actions.
        child: Semantics(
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
              enter: EnterSlot(onSend: _canSend ? _send : null),
              dictation: _dictation,
              tray: attachCurve,
              trayOpen: attachOpen,
              attach: true,
              mic: widget.voice != null,
              onAttach: openAttach,
              onInsert: insertContent,
              onMic: _live ? startVoice : null,
              // Decision AR: one finger up from the box pulls the switcher, as in zen.
              wrapper: (row) => switcherPullable(
                Listener(
                  onPointerDown: (event) => swipeFrom = event.position,
                  onPointerUp: swipeEnd,
                  onPointerCancel: (_) => swipeFrom = null,
                  child: row,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  void _send() {
    if (!_canSend) return;
    final workspace = _workspace;
    if (workspace == null) return;
    final text = _composer.text.trim();
    final reply = _reply;
    final thread = _thread;
    final members = channelMentionRows(workspace);
    final posted = postedText(widget.state, text, members);
    final resumes = reply != null && !(reply.hold?.answered ?? false);
    final goal = reply == null && thread == null;
    final sent = widget.onPost(
      posted.text,
      thread: reply?.id ?? thread?.id,
      mentions: posted.mentions,
      media: attached,
      resume: resumes,
      terms: goal ? widget.terms.at(DateTime.now()) : null,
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
      _dropCatchUp();
    });
    _dictation.clearNote();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !gliding) toBottom();
    });
  }

  String _at(int seconds) =>
      TimeOfDay.fromDateTime(DateTime.fromMillisecondsSinceEpoch(seconds * 1000)).format(context);
}

/// An author the fleet does not hold (decision BH): the resting tile with the
/// harness logo when the board's name starts with one it knows, else an empty
/// hairline square. No live state is drawn on it.
/// What a run's tile and its label share: whether either is held down, so
/// pressing the label presses the tile (decision BW).
class _Pressing extends StatefulWidget {
  const _Pressing({required this.builder});

  final Widget Function(bool down, void Function(bool) press) builder;

  @override
  State<_Pressing> createState() => _PressingState();
}

class _PressingState extends State<_Pressing> {
  bool _down = false;

  void _press(bool down) {
    if (mounted && _down != down) setState(() => _down = down);
  }

  @override
  Widget build(BuildContext context) => widget.builder(_down, _press);
}

/// A run's author tile as a button (decision BW): 32px drawn, 44px to the
/// finger (the 12px beside it is its free side), and the strip tile's press.
class _RunTile extends StatelessWidget {
  const _RunTile({
    required this.name,
    required this.down,
    required this.press,
    required this.onTap,
    required this.child,
  });

  final String name;
  final bool down;
  final void Function(bool) press;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: 'Open $name',
        excludeSemantics: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapDown: (_) => press(true),
          onTapUp: (_) => press(false),
          onTapCancel: () => press(false),
          onTap: onTap,
          child: SizedBox(
            width: AtSizes.hit,
            height: AtSizes.hit,
            child: Align(
              alignment: Alignment.topLeft,
              child: AnimatedScale(
                scale: down ? 0.97 : 1,
                duration: AtMotion.tPress,
                curve: AtMotion.easeOut,
                child: child,
              ),
            ),
          ),
        ),
      );
}

class _AwayMark extends StatelessWidget {
  const _AwayMark({required this.name, required this.size, required this.glyph});

  static const _harnessNames = ['codex', 'claude', 'hermes'];

  /// The board's own name for the author (`codex-2`, `ada`).
  final String name;
  final double size;
  final double glyph;

  @override
  Widget build(BuildContext context) {
    final lower = name.toLowerCase();
    String? kind;
    for (final harness in _harnessNames) {
      if (lower.startsWith(harness)) {
        kind = harness;
        break;
      }
    }
    return SizedBox(
      width: size,
      height: size,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: AtColors.tile,
          border: kind == null ? Border.all(color: AtColors.line) : null,
        ),
        child: kind == null
            ? null
            : Center(
                child: AgentLogo(kind, size: glyph, color: AtColors.mu),
              ),
      ),
    );
  }
}

/// An agent's mark: its own tile at 32 or 40, and — for the lead — a 2px ink
/// bar under it, never a word.
class _Mark extends StatelessWidget {
  const _Mark({
    required this.pane,
    required this.size,
    required this.glyph,
    required this.corner,
    required this.lead,
    required this.barGap,
    required this.stale,
    this.light = 0,
  });

  final Pane pane;
  final double size;
  final double glyph;
  final double corner;
  final bool lead;

  /// How far under the tile the lead's bar sits.
  final double barGap;
  final bool stale;

  /// Decision AE's light while a worker the lead started joins (BG).
  final double light;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: size,
    height: size,
    child: Stack(
      clipBehavior: Clip.none,
      children: [
        AgentTile(pane: pane, size: size, glyph: glyph, corner: corner, stale: stale, light: light),
        if (lead)
          Positioned(
            key: ValueKey('lead ${pane.id}'),
            left: 0,
            right: 0,
            bottom: -barGap,
            child: SizedBox(height: 2, child: ColoredBox(color: AtColors.ink)),
          ),
      ],
    ),
  );
}

/// `21 Nov`: the day a Unix time falls on, as the log's top line says it.
String dayMonth(int seconds) {
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  final day = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
  return '${day.day} ${months[day.month - 1]}';
}
