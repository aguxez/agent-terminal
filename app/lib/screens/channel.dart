/// A workspace's channel (decision BG): the terminal's rail, the members'
/// tiles, the log of what its agents and its board did, and zen's box — the
/// same attach tray and mic, and no Stop in Enter's slot. The log and the box
/// behave as zen's do (decision BI), from the same pieces in
/// `conversation.dart`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/rendering.dart' show CustomSemanticsAction, RenderProxyBox;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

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
import '../state/media.dart';
import '../state/since_left.dart' show sinceLabel;
import '../voice/voice_input.dart';
import 'attach_menu.dart';
import 'composer.dart';
import 'connection_line.dart';
import 'conversation.dart';
import 'goal_menu.dart' show goalFinished;
import 'home.dart' show AgentTile, HoldName;
import 'insets.dart';
import 'media_sheet.dart';
import 'markdown_view.dart';
import 'media_tiles.dart';
import 'mention_list.dart';
import 'menu_parts.dart' show BlurIn;
import 'next_row.dart';
import 'switcher_layer.dart';

/// Posts what the box holds; false when it never left the phone.
typedef ChannelPost = bool Function(
  String text, {
  String? thread,
  List<String> mentions,
  List<Attachment> media,
  bool resume,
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
    required this.onRetry,
    this.focusTask,
    this.onNext,
    this.skipped = const {},
    this.priority = const {},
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
    super.key,
  });

  final AppState state;

  /// The workspace whose board this is; its channel id comes from the fleet.
  final String workspaceId;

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

  /// The connection line's Retry now (decision AN).
  final VoidCallback onRetry;

  /// The next row's way to the agent waiting after this channel (decision
  /// AG); without it the foot has no next row.
  final void Function(Pane)? onNext;
  final Map<String, int> skipped;
  final Set<String> priority;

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

  /// Holding a goal line that is not over opens its menu (decision BP).
  final ValueChanged<ChannelGoal>? onGoalMenu;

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

class _ChannelScreenState extends State<ChannelScreen> with TickerProviderStateMixin, ConversationScroll<ChannelScreen>, PaneSwitcherHost<ChannelScreen> {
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
  late final _tray = AnimationController(
    vsync: this,
    duration: AtMotion.tEnter,
    reverseDuration: AtMotion.tExit,
  );
  late final _trayCurve = CurvedAnimation(
    parent: _tray,
    curve: AtMotion.easeOut,
    reverseCurve: AtMotion.reverseEaseOut,
  );
  List<Attachment> _attached = const [];
  String? _fileNote;

  /// The task the box answers: a hold's question, until it is sent or dropped.
  ChannelTask? _reply;

  /// The thread the screen shows in place of the channel's log: the task whose
  /// line was tapped, and the box addressed to it.
  ChannelTask? _thread;

  /// The open thread is a goal's (decision BO): [_thread] is its head, and
  /// the log holds its replies and its tasks.
  bool _goalThread = false;

  /// The goal's thread a task was opened from: Back returns there.
  ChannelTask? _parent;

  /// The `@` list's mark, and the box's text when Escape closed it.
  int _mentionSel = 0;
  String _mentionText = '';
  String? _mentionDismissed;
  Offset? _swipeFrom;
  bool _trayOpen = false;

  /// The box kept a post that never left the phone.
  bool _unsent = false;

  /// Decision AN: `connected` stays on the connection line for a moment after a drop.
  late final _beat = ConnectionBeat(() {
    if (mounted) setState(() {});
  });

  /// Your posts the board just took, by message id, with the label their
  /// outline had: each sweeps to ink once (decision AK).
  final _inking = <String, ({String from, DateTime at})>{};

  /// Posts just sent from here, by request: each fades in once while the log
  /// glides up to make room.
  final _arriving = <int, DateTime>{};

  /// Next opened the channel on this hold and the log has not shown it yet.
  bool _seekHold = false;

  static bool _fresh(DateTime at) => DateTime.now().difference(at) < AtMotion.tEnter * 2;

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
  Set<String> get switcherPriority => widget.priority;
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
    _left = widget.readAt?.call(null);
    _channelFrom = _left;
    // The phone may be put away with the channel open: it was read until then,
    // unless a screen over it (a terminal Next opened) was what you read.
    _lifecycle = AppLifecycleListener(onPause: () {
      if (ModalRoute.of(context)?.isCurrent ?? true) _read();
    });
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
    if (_seekHold) {
      _toHold();
    } else if (divider != null) {
      openAtDivider(_sinceKey);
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

  /// Older pages are read only once the log has opened where it opens.
  bool _armed = false;

  /// Scrolled near the top of what the channel's log holds, the page before
  /// it is asked for (decision BN).
  void _nearTop() {
    if (!_armed || _thread != null || !log.hasClients) return;
    if (log.position.pixels < _olderReach) widget.onReadOlder?.call();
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

  /// The channel's whole log, as it is drawn.
  List<ChannelEntry> _log(AppState state) {
    final id = state.channelOf(widget.workspaceId)?.id;
    final log = id == null ? null : state.channelById(id);
    return log?.ordered ?? const <ChannelEntry>[];
  }

  /// What the log shows: the channel's entries, or one thread's.
  List<ChannelEntry> _entries(AppState state) {
    final thread = _thread;
    final log = _log(state);
    if (thread == null) return channelEntries(log);
    if (_goalThread) return goalEntries(log, thread.id);
    return [
      for (final entry in log)
        if (entry is ChannelMessage && entry.thread == thread.id) entry,
    ];
  }

  List<PendingPost> _posts(AppState state) {
    final id = state.channelOf(widget.workspaceId)?.id;
    final thread = _thread;
    return [
      for (final post in id == null ? const <PendingPost>[] : state.pendingPosts(id))
        if (thread == null || post.thread == thread.id) post,
    ];
  }

  /// Zen's rule for new output (decision J): follow at the end, else
  /// `new below ↓`; your own post rises into place and inks once the board
  /// has it (decision AK).
  void _logChanged(AppState before) {
    final then = _entries(before);
    final now = _entries(widget.state);
    final postsThen = _posts(before);
    final postsNow = _posts(widget.state);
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
        (now.isEmpty || identical(then.last, now.last) || jsonEncode(then.last.toJson()) == jsonEncode(now.last.toJson()))) {
      return;
    }
    // The first batch: open where the log was left, or on the hold Next named.
    if (then.isEmpty && now.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _open());
      return;
    }
    final logged = {for (final e in now) if (e is ChannelMessage) e.id else if (e is ChannelGoal) e.id};
    final pending = {for (final p in postsNow) p.request};
    _inking.removeWhere((_, ink) => !_fresh(ink.at));
    final at = DateTime.now();
    for (final post in postsThen) {
      final id = post.postedId;
      if (id != null && !pending.contains(post.request) && logged.contains(id)) {
        _inking[id] = (from: 'you · sending …', at: at);
      }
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
    _read();
    _lifecycle.dispose();
    widget.onUnwatch();
    _beat.dispose();
    _dictation.dispose();
    _trayCurve.dispose();
    _tray.dispose();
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

  /// ↑ ↓ walk the list, Tab takes the marked member, Escape closes it.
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
    if (key == LogicalKeyboardKey.tab) {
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
      _live &&
      _boardFailure == null &&
      _dictation.idle &&
      (_composer.text.trim().isNotEmpty || _attached.isNotEmpty);

  /// Next's way in (decision BG): the question it opened on, brought into
  /// view where the log put it — no travel, the screen is new. With more
  /// below it, `new below ↓` says so, as zen's divider does (decision AH).
  void _toHold() {
    final held = _holdKey.currentContext;
    if (!mounted) return;
    _seekHold = false;
    if (held == null) {
      // The log has not come yet: wait for it. It came without the hold: open as usual.
      if (_entries(widget.state).isEmpty) {
        _seekHold = true;
      } else {
        restoreScroll();
      }
      return;
    }
    unawaited(Scrollable.ensureVisible(held, alignment: 0.2, duration: Duration.zero));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final more = !atBottom;
      follow = !more;
      if (more != newBelow) setState(() => newBelow = more);
    });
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
    setState(() {
      _thread = parent;
      _goalThread = parent != null;
      _parent = null;
      _threadFrom = null;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => restoreScroll());
  }

  @override
  Widget build(BuildContext context) {
    final workspace = _workspace;
    if (workspace == null) {
      return ColoredBox(
        color: AtColors.bg,
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(AtSpace.edgeSheet),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Lbl('// channel'),
                const SizedBox(height: AtSpace.space3),
                Text('This workspace is gone.', style: AtText.display),
                const SizedBox(height: AtSpace.space4),
                AtButton(label: 'Back', look: ButtonLook.ghost, onPressed: widget.onBack),
              ],
            ),
          ),
        ),
      );
    }
    final members = channelMembers(workspace);
    final thread = _thread;
    final dot = thread == null ? channelState(members) : _taskState(thread.state);
    // Back shuts an open switcher first, as in zen; in a thread it then goes
    // to the channel, as the rail's ← does.
    final screen = ColoredBox(
        color: AtColors.bg,
        // One column on a medium window, and room for a docked pane (decision BD).
        child: AtPaneSeat(
          localDocked: switcherDocked && switcherOpen,
          child: AtColumn(
            child: SafeArea(
              bottom: false,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _rail(workspace, dot, thread?.state),
                  if (thread == null) ...[
                    _memberStrip(members),
                    Expanded(child: _logView(workspace, members)),
                  ] else
                    // Decision BL: the head takes at most 55% of the room
                    // between the rail and the box; the log keeps the rest.
                    Expanded(
                      child: LayoutBuilder(
                        builder: (context, room) => Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            ConstrainedBox(
                              constraints: BoxConstraints(maxHeight: room.maxHeight * _headShare),
                              child: _threadHead(thread),
                            ),
                            Expanded(child: _logView(workspace, members)),
                          ],
                        ),
                      ),
                    ),
                  _foot(workspace, members),
                ],
              ),
            ),
          ),
        ),
      );
    return PopScope(
      canPop: thread == null && !switcherOpen,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (switcherOpen) {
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

  Widget _rail(Workspace workspace, AgentStatus dot, TaskState? task) {
    final thread = _thread;
    final path = thread == null ? '${workspace.label} › channel' : '${workspace.label} › #${thread.id}';
    final word = _boardFailure != null
        ? 'board unavailable'
        : task == TaskState.failed
            ? 'failed'
            : _stateWord(dot);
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
                            if (_boardFailure != null)
                              const StatusDot(hollow: true)
                            else
                              _dot(dot, task: task),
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
          ],
        ),
      );
  }

  /// The task as the thread's root: its title in zen's title type (the frame's .head h1), the one sentence of
  /// detail, and its state with its holder under them.
  static const _headShare = 0.55;

  Widget _threadHead(ChannelTask task) {
    final holder = taskHolder(widget.state, task);
    final line = '${taskWord(task.state)}${holder.isEmpty ? '' : ' · $holder'}';
    final dot = _taskState(task.state);
    final title = Text(task.title, style: AtText.title);
    final state = Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Row(
        children: [
          _dot(dot, task: task.state),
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
      ),
    );
    const padding = EdgeInsets.fromLTRB(AtSpace.space5, 2, AtSpace.space5, 14);
    const edge = BoxDecoration(border: Border(bottom: BorderSide(color: AtColors.line)));
    return LayoutBuilder(builder: (context, box) {
      final fold = task.detail.isEmpty
          ? null
          : _DetailFold.measure(context, task.detail, box.maxWidth - padding.horizontal);
      // Scrolls inside its 55% whatever it holds: a title alone can outgrow it.
      // A Container, so the hairline sits outside the padding as it always did.
      return Container(
        decoration: edge,
        child: SingleChildScrollView(
          primary: false,
          padding: padding,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              title,
              if (fold != null)
                _FoldedDetail(key: ValueKey(task.id), text: task.detail, fold: fold)
              else if (task.detail.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(task.detail, style: AtText.bodySoft),
                ),
              state,
            ],
          ),
        ),
      );
    });
  }

  /// Home's tiles at 40, needs you first, the lead marked by a 2px ink bar
  /// under its tile, never a word. A worker the lead just started takes AE's
  /// light (decision BG) on a cell around its tile, with a 1px ink edge.
  Widget _memberStrip(List<Pane> members) => Container(
        padding: const EdgeInsets.fromLTRB(AtSpace.space5, 4, AtSpace.space5, 12),
        decoration: const BoxDecoration(
          border: Border(bottom: BorderSide(color: AtColors.line)),
        ),
        child: Semantics(
          container: true,
          label: 'Members',
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [for (final pane in members) _member(pane)],
          ),
        ),
      );

  Widget _member(Pane pane) {
    Widget cell(double light) => Semantics(
          button: true,
          label: '${agentName(widget.state, pane)}${pane.member?.lead == true ? ', lead' : ''}, '
              '${_stateWord(pane.shown ?? AgentStatus.idle)}',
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
    return LightOnce(
      key: ValueKey('join-${pane.id}-${at.millisecondsSinceEpoch}'),
      builder: cell,
    );
  }

  /// The log's messages as last built, and what they were built from: typing
  /// repaints the screen on every key, and an unchanged log is handed back as
  /// is, so its messages are not laid out and their markdown not parsed again.
  ({AppState state, ChannelTask? thread, int? divider, Widget column})? _built;

  Widget _logView(Workspace workspace, List<Pane> members) {
    return Listener(
      onPointerDown: (_) => _closeTray(),
      child: withNewBelow(
        followed(
          SelectionArea(
            child: SingleChildScrollView(
              controller: log,
              padding: const EdgeInsets.fromLTRB(AtSpace.space5, 2, AtSpace.space5, 20),
              child: _HoldFromEnd(
                controller: log,
                above: _thread == null ? _channelLog?.older.length ?? 0 : 0,
                child: _column(workspace),
              ),
            ),
          ),
        ),
      ),
    );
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

  Widget _column(Workspace workspace) {
    final entries = _entries(widget.state);
    final divider = _divider(entries);
    final built = _built;
    if (built != null &&
        identical(built.state, widget.state) &&
        identical(built.thread, _thread) &&
        built.divider == divider) {
      return built.column;
    }
    final column = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_thread == null) ?_olderLine(entries),
        ..._logChildren(workspace, entries, divider: divider),
      ],
    );
    _built = (state: widget.state, thread: _thread, divider: divider, column: column);
    return column;
  }

  /// The log, oldest first: an agent's consecutive messages under one mark;
  /// your messages as the ink block; a task's line — and its hold — in place;
  /// what the host did in quiet mono.
  List<Widget> _logChildren(Workspace workspace, List<ChannelEntry> entries, {int? divider}) {
    final out = <Widget>[];
    var runPane = '';
    var run = <ChannelMessage>[];
    // A hold is the record of one ask: the first line that carries it draws it.
    final holds = <String>{};
    final ended = {
      for (final entry in entries)
        if (entry case ChannelHost(did: HostEnded(:final worker, :final name))) worker: name,
    };

    void flush() {
      if (run.isEmpty) return;
      out.add(_run(runPane, run));
      run = <ChannelMessage>[];
      runPane = '';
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
      if (i == divider) {
        flush();
        final from = _thread == null ? _channelFrom : _threadFrom;
        out.add(SinceLine(
          key: _sinceKey,
          ago: from == null ? null : sinceLabel(DateTime.now().difference(from)),
        ));
      }
      switch (entry) {
        case ChannelMessage(:final by, :final thread):
          switch (by) {
            case YouAuthor():
              flush();
              out.add(_you(entry, answered: _answered(entries, thread)));
            case AgentAuthor() || SomeoneAuthor():
              addRun(entry);
          }
        case ChannelTask(:final hold):
          flush();
          final drawHold = hold != null && holds.add(entry.id);
          // Unanswered, the question sits under its line; answered, it stands
          // in the line's place as the record of the ask, and the task's own
          // line comes back done, with what it left, when it finished.
          if (hold != null && !hold.answered) {
            out.add(_task(entry, entries));
            if (drawHold) out.add(_holdBlock(entry));
          } else {
            if (drawHold) out.add(_holdBlock(entry));
            if (hold == null || entry.state == TaskState.done || entry.state == TaskState.failed) {
              out.add(_task(entry, entries));
              // A failed task puts the board's reason where a done one leaves
              // its result (decision BH); a canceled one draws neither.
              if (entry.state == TaskState.done) out.add(_result(entry, 'result'));
              if (entry.state == TaskState.failed) out.add(_result(entry, 'reason'));
            }
          }
        case ChannelGoal():
          flush();
          out.add(_youGoal(entry));
          out.add(_goalLine(entry));
          if (goalResult(entry) case final result?) {
            out.add(_resultLine(entry.state == TaskState.failed ? 'reason' : 'result', result));
          }
          if (goalSaid(entry) case final said?) out.add(_hostLine(said));
        case ChannelUnknown():
          break;
        case ChannelHost(:final did):
          flush();
          final line = switch (did) {
            HostStarted(:final lead, :final workers) =>
              '${_paneName(lead, ended)} started ${[for (final id in workers) _paneName(id, ended)].join(' · ')}',
            HostEnded(:final lead, :final name) => '$name ended · ${_paneName(lead, ended)} has its work',
          };
          out.add(_hostLine(line));
      }
    }
    flush();
    for (final post in _posts(widget.state)) {
      out.add(_pending(post));
    }
    return out;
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
    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (held != null)
            _Mark(
              pane: held,
              size: 32,
              glyph: 18,
              corner: 8,
              lead: held.member?.lead == true,
              barGap: 5,
              stale: !_live,
            )
          else
            _AwayMark(name: name, size: 32, glyph: 18),
          const SizedBox(width: AtSpace.space3),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '$name · $time',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AtText.label.copyWith(color: AtColors.mu, letterSpacing: 0.02 * AtType.textLabel),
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
      ),
    );
  }

  Widget _body(ChannelMessage message) {
    final text = channelText(widget.state, message.text);
    // In a goal's thread, the goal's own replies need no `#`: only a reply in
    // one of its tasks' threads says which (decision BO).
    final ref = _goalThread && message.thread == _thread?.id ? null : message.thread;
    return Semantics(
      label: '${ref == null ? '' : '#$ref '}${text.isEmpty ? 'attached media' : text}',
      excludeSemantics: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (message.media.isNotEmpty) MessageMedia(media: message.media),
          if (message.media.isNotEmpty && text.isNotEmpty) const SizedBox(height: 10),
          if (text.isNotEmpty)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (ref != null)
                  Text(
                    '#$ref ',
                    style: AtText.mono.copyWith(fontSize: AtType.textBody * 0.85, color: AtColors.mu),
                  ),
                Flexible(child: MarkdownView(text)),
              ],
            ),
        ],
      ),
    );
  }

  /// Your message: zen's block, inked once the board has it (decision AK).
  Widget _you(ChannelMessage message, {required bool answered}) {
    final ink = _inking.isEmpty ? null : _inking[message.id];
    final from = ink != null && _fresh(ink.at) ? ink.from : null;
    return YouBlock(
      label: youLabel(context, at: message.at, answered: answered),
      text: channelText(widget.state, message.text),
      media: message.media,
      outlined: false,
      inkFrom: from,
      onInked: from == null ? null : () => _inking.remove(message.id),
    );
  }

  /// The message that opened a goal: your block, exactly as a top-level
  /// message of yours draws it (decision BO).
  Widget _youGoal(ChannelGoal goal) {
    final ink = _inking.isEmpty ? null : _inking[goal.id];
    final from = ink != null && _fresh(ink.at) ? ink.from : null;
    return YouBlock(
      label: youLabel(context, at: goal.at, answered: false),
      text: channelText(widget.state, goal.text),
      media: goal.media,
      outlined: false,
      inkFrom: from,
      onInked: from == null ? null : () => _inking.remove(goal.id),
    );
  }

  /// A post the board does not show yet: zen's outlined block, saying where
  /// it is; a failed one says so, and the whole block sends it again
  /// (decision BH).
  Widget _pending(PendingPost post) {
    final failed = post.delivery == Delivery.failed;
    final sentAt = _arriving[post.request];
    final block = YouBlock(
      label: failed
          ? switch (post.reason) {
              final reason? => 'you · not sent · $reason · tap to resend',
              null => 'you · not sent · tap to resend',
            }
          : post.media.isNotEmpty && post.uploaded < 1
              ? 'you · sending ${(post.uploaded * 100).floor()}%'
              : 'you · sending …',
      text: channelText(widget.state, post.text),
      media: [for (final item in post.media) item.media],
      outlined: true,
      onTap: failed ? () => widget.onRetryPost(post) : null,
      onArrived: sentAt != null && _fresh(sentAt) ? () => _arriving.remove(post.request) : null,
    );
    if (!failed) return block;
    return Semantics(button: true, label: 'Not sent, send again', child: block);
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

  /// A goal (decision BO): the task line's grid, with what it holds in the
  /// middle and its lead where a task names its holder. Tapped, it opens the
  /// goal's thread.
  Widget _goalLine(ChannelGoal goal) {
    final holder = goalHolder(widget.state, goal);
    final word = taskWord(goal.state);
    final tasks = goalTasks(goal.tasks);
    // The goal's own thread, never its tasks' (decision BR): the channel's
    // entries leave its replies out, so the whole log is counted.
    final fresh = _thread == null ? _newIn(_log(widget.state), goal.id) : 0;
    return _row(
      id: goal.id,
      middle: tasks,
      fresh: fresh,
      state: goal.state,
      line: '$word${holder.isEmpty ? '' : ' · $holder'}',
      label: 'goal ${goal.id}, ${tasks.isEmpty ? '0 tasks' : tasks}, $word${holder.isEmpty ? '' : ', $holder'}'
          '${fresh > 0 ? ', $fresh new replies' : ''}',
      onTap: () => _openThread(goalHead(widget.state, goal), goal: true),
      onHold: switch (widget.onGoalMenu) {
        final open? when !goalFinished(goal) => () => open(goal),
        _ => null,
      },
    );
  }

  /// A log line's press: a tap, and with [onHold] the app's hold for more
  /// about a row (the workspace menu's), which a screen reader long-presses.
  Widget _press({required String label, required VoidCallback onTap, VoidCallback? onHold, required Widget child}) {
    if (onHold != null) return HoldName(label: label, onTap: onTap, onOpen: onHold, child: child);
    return Semantics(button: true, label: label, excludeSemantics: true, child: Pressable(onTap: onTap, child: child));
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
  }) {
    final dot = _taskState(state);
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
        child: DecoratedBox(
          decoration: const BoxDecoration(
            border: Border(top: BorderSide(color: AtColors.line)),
          ),
          child: Container(
            constraints: const BoxConstraints(minHeight: 44),
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Row(
              children: [
                SizedBox(
                  width: 3 * AtType.textMono * 0.6,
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
                SizedBox(
                  width: 132,
                  child: Row(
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
                  ),
                ),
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

  /// What a finished task left, under its line: the design's `.result`, the
  /// verb in the tool line's column and the value beside it. A failed task
  /// puts the board's reason there instead, under `reason` (decision BH).
  Widget _result(ChannelTask task, String label) {
    final result = task.result;
    if (result == null || result.isEmpty) return const SizedBox.shrink();
    return _resultLine(label, result);
  }

  static Widget _resultLine(String label, String result) {
    return Padding(
      padding: const EdgeInsets.only(top: 2, bottom: 9),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 6 * AtType.textMono * 0.6,
            child: Text(label, style: AtText.mono.copyWith(fontSize: 12, color: AtColors.mu)),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(result, style: AtText.mono.copyWith(fontSize: 12, color: AtColors.inkSoft)),
          ),
        ],
      ),
    );
  }

  /// A thread opens at its own divider when it took replies since you last
  /// opened it (decision BK), and its task line's count clears.
  void _openThread(ChannelTask task, {bool goal = false}) {
    remember();
    switchLog();
    final since = _opened[task.id] ?? widget.readAt?.call(task.id) ?? _left;
    final seen = _seenUntil();
    if (seen != null) _opened[task.id] = seen;
    setState(() {
      // A task opened from a goal's thread returns to it.
      _parent = _goalThread && !goal ? _thread : null;
      _thread = task;
      _goalThread = goal;
      _threadFrom = since;
      _reply = null;
    });
    _closeTray();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_divider(_entries(widget.state)) != null) {
        openAtDivider(_sinceKey);
      } else {
        _threadFrom = null;
        restoreScroll();
      }
    });
  }

  /// The hold under its task's line: who needs you, the question, and — until
  /// it is answered — Resume and Reply. Answered, it stays as the record.
  /// Keyed when Next opened the channel on it ([ChannelScreen.focusTask]).
  Widget _holdBlock(ChannelTask task) {
    final hold = _hold(task);
    return task.id == widget.focusTask ? KeyedSubtree(key: _holdKey, child: hold) : hold;
  }

  Widget _hold(ChannelTask task) {
    final hold = task.hold!;
    final name = authorName(widget.state, hold.by);
    final pane = hold.by is AgentAuthor ? (hold.by as AgentAuthor).pane : null;
    final held = pane == null ? null : widget.state.paneById(pane);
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
                  child: Center(
                    child: AgentLogo(
                      held?.agent?.harness.name ?? (hold.by as AgentAuthor).profile,
                      size: 18,
                      color: AtColors.needInk,
                    ),
                  ),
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
              child: InlineText(
                style: AtText.question,
                runs: linkRuns(channelText(widget.state, hold.text)),
              ),
            ),
            if (!answered)
              SelectionContainer.disabled(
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
                    AtButton(
                      label: 'Reply',
                      small: true,
                      expand: false,
                      onPressed: () => _startReply(task),
                    ),
                  ],
                ),
              ),
              ),
          ],
        ),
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

  Widget _foot(Workspace workspace, List<Pane> members) {
    final reply = _reply;
    final thread = _thread;
    final mention = _mention;
    return Container(
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: AtColors.line)),
      ),
      padding: EdgeInsets.only(bottom: bottomGap(context)),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Keyed, as zen's foot is: a line coming or going above the box
          // must not rebuild the box, or the keyboard loses what it was composing.
          NextSlot(
            key: const ValueKey('next'),
            row: nextRowFor(
              widget.state,
              skipped: widget.skipped,
              priority: widget.priority,
              onNext: widget.onNext,
            ),
          ),
          // Decision AN: while devbox is away the connection line takes the
          // place above the box; the board's own line waits behind it.
          if (connectionLineFor(widget.state, _beat, widget.onRetry) case final line?)
            KeyedSubtree(key: const ValueKey('line'), child: line),
          // Decision BH: the board is away. AN's line above the box, holding
          // the host's reason; the log and the draft stay as they are.
          if (_boardFailure case final reason? when !_beat.showing(widget.state.connection))
            Padding(
              key: const ValueKey('board'),
              padding: const EdgeInsets.fromLTRB(AtSpace.edgeInput, 6, AtSpace.edgeInput, 0),
              child: BoardLine(reason: reason, onRetry: widget.onWatch),
            ),
          Padding(
            key: const ValueKey('notes'),
            padding: const EdgeInsets.symmetric(horizontal: AtSpace.edgeInput),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (reply != null)
                  SizedBox(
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
                              child: const Center(
                                child: Glyph(GlyphShape.close, size: 14, color: AtColors.mu),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                if (_attached.isNotEmpty)
                  AttachedStrip(
                    media: _attached,
                    onRemove: _unattach,
                    onAdd: _openAttach,
                  ),
                if (_fileNote case final note?)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: BlurIn(key: ValueKey(note), child: FileNote(text: note)),
                  ),
                if (_dictation.note case final note?)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: VoiceNoteLine(note: note, onSettings: widget.onVoiceSettings),
                  ),
                if (_unsent)
                  const Padding(
                    padding: EdgeInsets.only(bottom: 8),
                    child: unsentNote,
                  ),
              ],
            ),
          ),
          // The @ list sits right above the box, where zen draws its slash list.
          if (mention != null)
            MentionList(
              key: const ValueKey('mention'),
              state: widget.state,
              rows: mention.rows,
              query: mention.query,
              selected: _mentionSel.clamp(0, mention.rows.length - 1),
              onPick: _pickMention,
              stale: !_live,
            ),
          Padding(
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
                        const CustomSemanticsAction(label: 'Attach media or files'): _openAttach,
                        if (widget.voice != null) const CustomSemanticsAction(label: 'Dictate a message'): _startVoice,
                      },
                child: Focus(
                  focusNode: _dictation.focusNode,
                  child: ComposerRow(
                controller: _composer,
                focus: _focus,
                enter: SizedBox(
                  width: 48,
                  height: AtSizes.hit,
                  child: AtButton(
                    label: '↵',
                    small: true,
                    onPressed: _canSend ? _send : null,
                  ),
                ),
                dictation: _dictation,
                tray: _trayCurve,
                trayOpen: _trayOpen,
                attach: true,
                mic: widget.voice != null,
                onAttach: _openAttach,
                onMic: _live ? _startVoice : null,
                onSubmitted: (_) => _submit(),
                // Taking a member keeps the keyboard up; a real send closes it, as zen's slash list does.
                onEditingComplete: () {
                  if (_mention == null) _focus.unfocus();
                },
                // Decision AR: one finger up from the box pulls the switcher, as in zen.
                wrapper: (row) => switcherPullable(Listener(
                  onPointerDown: (event) => _swipeFrom = event.position,
                  onPointerUp: _swipeEnd,
                  onPointerCancel: (_) => _swipeFrom = null,
                  child: row,
                )),
              ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Enter takes the member the list marks while it is open; otherwise it sends.
  void _submit() {
    final list = _mention;
    if (list == null) {
      _send();
      return;
    }
    _pickMention(list.rows[_mentionSel.clamp(0, list.rows.length - 1)]);
  }

  void _send() {
    if (!_canSend) return;
    final text = _composer.text.trim();
    final reply = _reply;
    final thread = _thread;
    final members = channelMentionRows(_workspace ?? widget.state.workspaceById(widget.workspaceId)!);
    final posted = postedText(widget.state, text, members);
    final resumes = reply != null && !(reply.hold?.answered ?? false);
    final sent = widget.onPost(
      posted.text,
      thread: reply?.id ?? thread?.id,
      mentions: posted.mentions,
      media: _attached,
      resume: resumes,
    );
    if (!sent) {
      setState(() => _unsent = true);
      return;
    }
    _composer.clear();
    setState(() {
      _attached = const [];
      _fileNote = null;
      _reply = null;
      _unsent = false;
      _dropCatchUp();
    });
    _dictation.clearNote();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !gliding) toBottom();
    });
  }

  Future<void> _startVoice() async {
    if (!_dictation.idle) return;
    await _dictation.start();
    if (_dictation.voicing || _dictation.note != null) _closeTray();
  }

  void _closeTray() {
    if (!_trayOpen) return;
    setState(() => _trayOpen = false);
    if (MediaQuery.disableAnimationsOf(context)) {
      _tray.value = 0;
    } else {
      _tray.reverse();
    }
  }

  void _openTray() {
    if (_trayOpen) return;
    setState(() => _trayOpen = true);
    if (MediaQuery.disableAnimationsOf(context)) {
      _tray.value = 1;
    } else {
      _tray.forward();
    }
  }

  /// A left swipe on the box slides the tray out, a right one folds it back.
  void _swipeEnd(PointerUpEvent event) {
    final from = _swipeFrom;
    _swipeFrom = null;
    if (from == null) return;
    final d = event.position - from;
    if (d.dx.abs() < boxSwipe || d.dx.abs() <= d.dy.abs()) return;
    if (_dictation.phase == DictationPhase.listening) {
      if (d.dx > 0) unawaited(_dictation.cancel());
      return;
    }
    if (!_dictation.idle) return;
    if (d.dx < 0) {
      _openTray();
    } else {
      _closeTray();
    }
  }

  /// The + in the tray: Media or Files, then the sheet that picks.
  Future<void> _openAttach() async {
    final choice = await showAttachMenu(context);
    if (!mounted || choice == null) return;
    // The pop resolves as the menu starts leaving; the next sheet waits for it to go.
    if (!MediaQuery.disableAnimationsOf(context)) await Future<void>.delayed(AtMotion.tExit);
    if (!mounted) return;
    if (choice == AttachChoice.media) {
      await _openMedia();
    } else {
      await _openFiles();
    }
  }

  Future<void> _openMedia() async {
    _focus.unfocus();
    final picked = await widget.pickMedia(context, _attached);
    if (!mounted) return;
    _closeTray();
    if (picked != null && picked.isNotEmpty) {
      setState(() {
        _attached = [...picked, ..._attached.where((a) => a.file != null)];
        _fileNote = null;
      });
    }
    _focus.requestFocus();
  }

  Future<void> _openFiles() async {
    _focus.unfocus();
    final FilePick pick;
    try {
      final picked = await widget.pickFiles();
      if (picked == null || picked.isEmpty) {
        if (mounted) _focus.requestFocus();
        return;
      }
      pick = await attachFiles(picked);
    } on Object catch (error) {
      debugPrint('file pick failed: $error');
      if (!mounted) return;
      setState(() => _fileNote = '// that file could not be read · try again');
      _focus.requestFocus();
      return;
    }
    if (!mounted) return;
    _closeTray();
    final held = {for (final a in _attached) a.id};
    setState(() {
      _attached = [..._attached, ...pick.attached.where((a) => held.add(a.id))];
      _fileNote = switch (pick.tooBig) {
        final big? =>
          '// ${big.name} is ${fileSize(big.size).replaceAll(' ', '\u00a0')} · files go up to '
              '${fileMax ~/ 1000000}\u00a0MB',
        null => null,
      };
    });
    _focus.requestFocus();
  }

  void _unattach(Attachment item) {
    setState(() {
      _attached = [for (final a in _attached) if (a.id != item.id) a];
      _fileNote = null;
    });
  }

  String _at(int seconds) => TimeOfDay.fromDateTime(
        DateTime.fromMillisecondsSinceEpoch(seconds * 1000),
      ).format(context);

  static String _stateWord(AgentStatus status) => switch (status) {
        AgentStatus.blocked => 'needs you',
        AgentStatus.working => 'working',
        AgentStatus.done => 'finished',
        AgentStatus.idle => 'resting',
      };
}

/// An author the fleet does not hold (decision BH): the resting tile with the
/// harness logo when the board's name starts with one it knows, else an empty
/// hairline square. No live state is drawn on it.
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
            : Center(child: AgentLogo(kind, size: glyph, color: AtColors.mu)),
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
                child: const SizedBox(height: 2, child: ColoredBox(color: AtColors.ink)),
              ),
          ],
        ),
      );
}

/// How a long task description folds (decision BL): the lines it draws at the
/// head's width, and the height of the first [shown] of them and of all.
final class _DetailFold {
  const _DetailFold({required this.lines, required this.shown, required this.full});

  /// Past this many drawn lines a description folds.
  static const cap = 4;

  final int lines;
  final double shown;
  final double full;

  int get more => lines - cap;

  /// The fold for [text] at [width], or null when it draws [cap] lines or fewer.
  static _DetailFold? measure(BuildContext context, String text, double width) {
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    TextPainter paint({int? maxLines}) => TextPainter(
          text: TextSpan(text: text, style: AtText.bodySoft),
          textDirection: direction,
          textScaler: scaler,
          maxLines: maxLines,
        )..layout(maxWidth: width);
    final all = paint();
    final lines = all.computeLineMetrics().length;
    final full = all.height;
    all.dispose();
    if (lines <= cap) return null;
    final first = paint(maxLines: cap);
    final shown = first.height;
    first.dispose();
    return _DetailFold(lines: lines, shown: shown, full: full);
  }
}

/// A description past [_DetailFold.cap] lines: folded with its last line
/// fading and zen's `+ N more lines` (decision O); a tap unfolds it in place
/// with zen's fold timing (decision AI).
class _FoldedDetail extends StatefulWidget {
  const _FoldedDetail({required this.text, required this.fold, super.key});

  final String text;
  final _DetailFold fold;

  @override
  State<_FoldedDetail> createState() => _FoldedDetailState();
}

class _FoldedDetailState extends State<_FoldedDetail> with SingleTickerProviderStateMixin {
  bool _open = false;
  late final _run = AnimationController(
    vsync: this,
    duration: AtMotion.tEnter,
    reverseDuration: AtMotion.tClose,
  );
  late final _size = CurvedAnimation(
    parent: _run,
    curve: AtMotion.easeOut,
    // 1 → 0: closing is a morph on screen, so it runs the ease-in-out mirrored.
    reverseCurve: const FlippedCurve(AtMotion.easeInOut),
  );

  @override
  void dispose() {
    _size.dispose();
    _run.dispose();
    super.dispose();
  }

  void _toggle() {
    setState(() => _open = !_open);
    if (MediaQuery.disableAnimationsOf(context)) {
      _run.value = _open ? 1 : 0;
    } else if (_open) {
      _run.forward();
    } else {
      _run.reverse();
    }
  }

  @override
  Widget build(BuildContext context) {
    final fold = widget.fold;
    final line = fold.shown / _DetailFold.cap;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: AnimatedBuilder(
            animation: _size,
            child: Text(widget.text, style: AtText.bodySoft),
            builder: (context, text) {
              final open = _size.value;
              final height = fold.shown + (fold.full - fold.shown) * open;
              final clipped = ClipRect(
                child: Align(
                  alignment: Alignment.topLeft,
                  heightFactor: height / fold.full,
                  child: text,
                ),
              );
              if (open >= 1) return clipped;
              // The last line shown fades out, so the cut reads as more to come.
              return ShaderMask(
                blendMode: BlendMode.dstIn,
                shaderCallback: (bounds) => LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: [((bounds.height - line) / bounds.height).clamp(0.0, 1.0), 1],
                  colors: [const Color(0xFF000000), Color.fromRGBO(0, 0, 0, open)],
                ).createShader(bounds),
                child: clipped,
              );
            },
          ),
        ),
        FoldLink(open: _open, more: fold.more, onTap: _toggle),
      ],
    );
  }
}

/// `21 Nov`: the day a Unix time falls on, as the log's top line says it.
String dayMonth(int seconds) {
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  final day = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
  return '${day.day} ${months[day.month - 1]}';
}

/// Keeps the reader's distance from the end of the log when a page lands
/// above (decision BN). It corrects the scroll offset in the layout that grew
/// the log, so the frame that draws the new page never shows the jump.
class _HoldFromEnd extends SingleChildRenderObjectWidget {
  const _HoldFromEnd({required this.controller, required this.above, required super.child});

  final ScrollController controller;

  /// How many entries sit in pages above the newest one; growing, a page landed.
  final int above;

  @override
  _RenderHoldFromEnd createRenderObject(BuildContext context) => _RenderHoldFromEnd(controller, above);

  @override
  void updateRenderObject(BuildContext context, _RenderHoldFromEnd renderObject) {
    renderObject
      ..controller = controller
      ..above = above;
  }
}

class _RenderHoldFromEnd extends RenderProxyBox {
  _RenderHoldFromEnd(this.controller, this._above) : _laidAbove = _above;

  ScrollController controller;
  int _above;
  int _laidAbove;

  set above(int value) {
    if (value == _above) return;
    _above = value;
    markNeedsLayout();
  }

  @override
  void performLayout() {
    final before = hasSize ? size.height : null;
    super.performLayout();
    final landed = _above > _laidAbove;
    _laidAbove = _above;
    if (!landed || before == null || !controller.hasClients) return;
    final grew = size.height - before;
    if (grew > 0) controller.position.correctBy(grew);
  }
}
