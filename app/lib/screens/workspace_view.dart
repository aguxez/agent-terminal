/// A workspace (decisions CH, CL, CM, CN): its agents in one strip, its goals
/// grouped by what they ask of you, and the box that sends a new one with its
/// terms. A workspace with no lead yet lists its agents by name instead.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart' show CustomSemanticsAction;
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
import '../state/derive.dart';
import '../state/goal_terms.dart';
import '../state/media.dart';
import '../state/term_dials.dart';
import '../state/workspace_goals.dart';
import '../voice/voice_input.dart';
import 'agent_peek_of.dart';
import 'attach_menu.dart' show pickPhoneFiles;
import 'box_attach.dart';
import 'composer.dart';
import 'connection_line.dart';
import 'conversation.dart';
import 'focus_ring.dart';
import 'fold_slot.dart';
import 'goal_row.dart';
import 'insets.dart';
import 'mention_list.dart';
import 'menu_parts.dart' show BlurIn;
import 'pending_post.dart';
import 'receiver_line.dart';
import 'strip_tile.dart';
import 'surface.dart';
import 'term_dials.dart';

/// Sends what the box holds to [channel] as a new goal; false keeps the draft.
typedef GoalPost = bool Function(
  String channel,
  String text, {
  List<String> mentions,
  List<Attachment> media,
  GoalTerms? terms,
});

/// How near the end of the list asks for the page before the log's oldest.
const _olderReach = 400.0;

class WorkspaceScreen extends StatefulWidget {
  const WorkspaceScreen({
    required this.state,
    required this.workspaceId,
    required this.onBack,
    required this.onOpenGoal,
    required this.onOpenAgent,
    required this.onWatch,
    required this.onUnwatch,
    required this.onPost,
    required this.onRetryPost,
    required this.onDeletePost,
    required this.onRetry,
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

  /// A goal's row: its number, without `#`.
  final ValueChanged<String> onOpenGoal;

  /// An agent's tile or row: its peek (decision CJ).
  final ValueChanged<Pane> onOpenAgent;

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

/// One row of the list under the head.
sealed class _Row {
  const _Row();
}

final class _Strip extends _Row {
  const _Strip();
}

final class _Section extends _Row {
  const _Section(this.word, this.count, {this.first = false});

  final String word;
  final int count;
  final bool first;
}

final class _Goal extends _Row {
  const _Goal(this.goal);

  final WorkspaceGoal goal;
}

final class _Agent extends _Row {
  const _Agent(this.pane);

  final Pane pane;
}

final class _NoLead extends _Row {
  const _NoLead(this.shells, {required this.board});

  final int shells;

  /// A board runs here, so a first goal can start a lead.
  final bool board;
}

final class _OlderFailed extends _Row {
  const _OlderFailed();
}

/// The workspace read once per change of the fleet or the log, so typing and
/// the box's motion never read the log again (docs/PERFORMANCE.md).
final class _Read {
  _Read(AppState state, String workspaceId)
      : workspaces = state.workspaces,
        board = state.channelOf(workspaceId) != null,
        log = _logOf(state, workspaceId),
        model = workspaceModel(state, workspaceId);

  final List<Workspace> workspaces;

  /// A board runs here: the workspace has a channel.
  final bool board;
  final ChannelLog? log;
  final WorkspaceModel model;

  late final rows = _rowsOf(model, board: board, olderFailed: log?.olderFailure != null);

  static ChannelLog? _logOf(AppState state, String workspaceId) {
    final channel = state.channelOf(workspaceId)?.id;
    return channel == null ? null : state.channelById(channel);
  }

  bool holds(AppState state, String workspaceId) =>
      identical(workspaces, state.workspaces) && identical(log, _logOf(state, workspaceId));
}

List<_Row> _rowsOf(WorkspaceModel model, {required bool board, required bool olderFailed}) {
  if (!model.led) {
    if (model.loading) return const [];
    return [
      _Section('agents', model.agents.length, first: true),
      for (final pane in model.agents) _Agent(pane),
      _NoLead(model.shells, board: board),
    ];
  }
  final groups = [
    ('needs you', model.needsYou),
    ('working', model.working),
    ('finished', model.finished),
  ].where((group) => group.$2.isNotEmpty);
  return [
    const _Strip(),
    for (final (i, (word, goals)) in groups.indexed) ...[
      _Section(word, goals.length, first: i == 0),
      for (final goal in goals) _Goal(goal),
    ],
    if (olderFailed) const _OlderFailed(),
  ];
}

class _WorkspaceScreenState extends State<WorkspaceScreen> with TickerProviderStateMixin, BoxAttach<WorkspaceScreen> {
  final _composer = TextEditingController();
  final _focus = FocusNode();
  final _scroll = ScrollController();
  final _strip = GlobalKey();
  final _dials = GlobalKey<TermDialsState>();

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

  bool get _canSend =>
      _live &&
      _channel != null &&
      _boardFailure == null &&
      _dictation.idle &&
      (_composer.text.trim().isNotEmpty || attached.isNotEmpty);

  TermsChoice? get _stored {
    final channel = _channel;
    return channel == null ? null : widget.terms?.call(channel);
  }

  TermsChoice get _terms => _picked ?? rememberedDials(_stored);

  @override
  void initState() {
    super.initState();
    _composer.addListener(_repaint);
    _focus.onKeyEvent = (_, event) => _mentions.onKey(widget.state, _mention, event);
    _watch();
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
    if (_watched case final channel?) widget.onUnwatch(channel);
    _lifecycle.dispose();
    _beat.dispose();
    _slow.dispose();
    _dictation.dispose();
    _composer.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _repaint() {
    if (!mounted) return;
    _mentions.typed();
    setState(() {});
  }

  MentionMatches? get _mention => _mentions.matches(widget.state, _workspace);

  void _openGoal(String goal) {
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

  void _send() {
    if (!_canSend) return;
    final workspace = _workspace;
    final channel = _channel;
    if (workspace == null || channel == null) return;
    final posted = postedText(widget.state, _composer.text.trim(), channelMentionRows(workspace));
    final terms = _terms;
    final sent = widget.onPost(
      channel,
      posted.text,
      mentions: posted.mentions,
      media: attached,
      terms: terms.at(DateTime.now()),
    );
    if (!sent) {
      setState(() => _unsent = true);
      return;
    }
    _dials.currentState?.close();
    _composer.clear();
    setState(() {
      attached = const [];
      fileNote = null;
      _unsent = false;
      _picked = null;
    });
    widget.onTerms?.call(channel, terms);
    _dictation.clearNote();
    _toTop();
  }

  /// A new goal heads its group, so the list goes back to where it lands.
  void _toTop() {
    if (!_scroll.hasClients || _scroll.offset <= 0) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _scroll.jumpTo(0);
    } else {
      unawaited(_scroll.animateTo(0, duration: AtMotion.tEnter, curve: AtMotion.easeOut));
    }
  }

  bool _onScroll(ScrollNotification notification) {
    final channel = _channel;
    if (channel != null &&
        notification.depth == 0 &&
        notification.metrics.axis == Axis.vertical &&
        notification.metrics.extentAfter < _olderReach) {
      widget.onReadOlder?.call(channel);
    }
    return false;
  }

  /// A swipe right on the strip scrolls it, and a table or code block that can
  /// still scroll back keeps its own (decision CH).
  bool _backAllowed(Offset at) {
    final strip = _strip.currentContext?.findRenderObject();
    if (strip is RenderBox && strip.hasSize && (strip.localToGlobal(Offset.zero) & strip.size).contains(at)) {
      return false;
    }
    return !scrollsBack(at, viewId: View.of(context).viewId);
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
    }
    final column = AtColumn(
      child: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Stack(
                children: [
                  Positioned.fill(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        _rail(workspace),
                        Expanded(child: _list(workspace, read)),
                      ],
                    ),
                  ),
                  // Over the list, so its swipe is first in the arena; every
                  // other touch goes through.
                  Positioned.fill(
                    child: SurfaceZone(
                      dir: 1,
                      begin: () => SurfaceHandle.of(context)?.swipeAway(),
                      allow: _backAllowed,
                      child: const SizedBox.expand(),
                    ),
                  ),
                ],
              ),
            ),
            if (_channel != null) _foot(workspace, read.model),
          ],
        ),
      ),
    );
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): widget.onBack},
      child: Focus(
        autofocus: true,
        child: ColoredBox(color: AtColors.bg, child: AtPaneSeat(child: column)),
      ),
    );
  }

  Widget _rail(Workspace workspace) {
    final path = workspace.path;
    final host = widget.state.host;
    return Padding(
      padding: const EdgeInsets.fromLTRB(AtSpace.space1, AtSpace.space2, AtSpace.edgeSheet, AtSpace.space2),
      child: Row(
        children: [
          Semantics(
            container: true,
            button: true,
            label: 'Back to Home',
            excludeSemantics: true,
            onTap: widget.onBack,
            child: FocusRing(
              onActivate: widget.onBack,
              child: Pressable(
                onTap: widget.onBack,
                child: const SizedBox.square(dimension: AtSizes.hit, child: Center(child: Glyph(GlyphShape.back))),
              ),
            ),
          ),
          const SizedBox(width: AtSpace.space1),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Semantics(
                  header: true,
                  child: Text(workspace.label, maxLines: 1, overflow: TextOverflow.ellipsis, style: AtText.display),
                ),
                const SizedBox(height: AtSpace.spaceHalf),
                Lbl(path == null ? host : '$host › ${shortFolder(path)}'),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _list(Workspace workspace, _Read read) {
    final rows = read.rows;
    return NotificationListener<ScrollNotification>(
      onNotification: _onScroll,
      child: ListView.builder(
        controller: _scroll,
        padding: EdgeInsets.zero,
        physics: const AlwaysScrollableScrollPhysics(),
        itemCount: rows.length,
        itemBuilder: (context, i) => switch (rows[i]) {
          _Strip() => _agentStrip(workspace, read.model),
          _Section(:final word, :final count, :final first) => _section(word, count, first: first),
          _Goal(:final goal) => GoalRow(
              key: ValueKey('goal ${goal.id}'),
              goal: goal.rowSince(_since(goal.id)),
              lit: _lights(goal.id),
              onTap: () => _openGoal(goal.id),
            ),
          _Agent(:final pane) => _AgentRow(
              key: ValueKey('agent ${pane.id}'),
              agent: tileAgent(widget.state, pane),
              tab: pane.tab,
              onTap: () => widget.onOpenAgent(pane),
            ),
          _NoLead(:final shells, :final board) => _note(shells, board: board),
          _OlderFailed() => Padding(
              padding: const EdgeInsets.symmetric(horizontal: AtSpace.edgeSheet),
              child: OlderFailedLine(
                onRetry: switch (_channel) {
                  final channel? => () => widget.onRetryOlder?.call(channel),
                  null => null,
                },
              ),
            ),
        },
      ),
    );
  }

  Widget _agentStrip(Workspace workspace, WorkspaceModel model) {
    final count = model.agents.length;
    return Semantics(
      key: const ValueKey('strip'),
      container: true,
      explicitChildNodes: true,
      label: 'Agents in ${workspace.label}',
      child: SingleChildScrollView(
        key: _strip,
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 0, AtSpace.edgeSheet, AtSpace.space3),
        child: Row(
          children: [
            for (final pane in model.agents)
              Padding(
                key: ValueKey(pane.id),
                padding: const EdgeInsets.only(right: AtSpace.space1),
                child: StripTile(
                  agent: tileAgent(widget.state, pane, leads: model.leads[pane.id]),
                  onTap: () => widget.onOpenAgent(pane),
                ),
              ),
            const SizedBox(width: AtSpace.space2),
            Lbl(count == 1 ? '1 agent' : '$count agents'),
          ],
        ),
      ),
    );
  }

  Widget _section(String word, int count, {required bool first}) => Semantics(
        header: true,
        child: Container(
          padding: EdgeInsets.fromLTRB(
            AtSpace.edgeSheet,
            first ? AtSpace.space2 : AtSpace.space5,
            AtSpace.edgeSheet,
            AtSpace.space2,
          ),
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

  Widget _foot(Workspace workspace, WorkspaceModel model) {
    final channel = _channel!;
    final mention = _mention;
    final pending = _newGoals(widget.state, channel);
    final hasLead = model.leads.isNotEmpty || model.agents.any((pane) => pane.member?.lead ?? false);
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
                ReceiverLine(NewGoalReceiver(workspace.label, hasLead: hasLead)),
                TermDials(
                  key: _dials,
                  choice: _terms,
                  remembered: rememberedDials(_stored),
                  onChanged: (choice) => setState(() => _picked = choice),
                  box: _box(),
                ),
              ],
            ),
          ),
        ],
      ),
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
