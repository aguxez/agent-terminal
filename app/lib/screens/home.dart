/// Home: one row per project, agent icons on the right, detail in the sheet.
library;

import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/layout.dart';
import '../design/motion.dart';
import '../design/pane.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import '../state/settings.dart';
import '../voice/voice_session.dart';
import 'hold_ring.dart';
import 'surface.dart';
import 'voice_glyph.dart';

/// What a swipe left on a workspace row does (decision BU): the channel comes
/// in under the finger, and screen readers get the same as an action.
final class ChannelSwipe {
  const ChannelSwipe({required this.begin, required this.open, this.nudge = false, this.onNudged});

  /// Brings the workspace's channel in under the finger; null when it has none to bring.
  final SurfaceGesture? Function(Workspace workspace) begin;

  /// The screen reader's `Open channel`.
  final ValueChanged<Workspace> open;

  /// The first channel row slides once to show the swipe is there.
  final bool nudge;
  final VoidCallback? onNudged;
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    required this.state,
    required this.settings,
    required this.onOpenAgent,
    required this.onOpenWorkspace,
    required this.onAgentMenu,
    required this.onHomeMenu,
    required this.onSettings,
    required this.onRetry,
    required this.onPairAgain,
    this.onOpenDrawer,
    this.onSessions,
    this.onHosts,
    this.onNext,
    this.freshWorkspace,
    this.priority = const {},
    this.voice,
    this.channelSwipe,
    super.key,
  });

  final AppState state;
  final Settings settings;

  /// Folders marked priority (decision AP): their rows carry the mark and
  /// their agents lead Next.
  final Set<String> priority;
  final ValueChanged<Pane> onOpenAgent;

  /// Holds a workspace row: the workspace menu for that row.
  final ValueChanged<Workspace> onOpenWorkspace;

  /// Taps a workspace row: its drawer; null leaves the tap with nothing to do.
  final ValueChanged<Workspace>? onOpenDrawer;

  /// Holds an agent icon: that agent's options.
  final ValueChanged<Pane> onAgentMenu;

  /// The foot's **Next** (decision AG): opens that agent's terminal.
  final ValueChanged<Pane>? onNext;

  /// Holds empty space: the Home menu (decision AA).
  final VoidCallback onHomeMenu;

  /// Taps `[ session ]` in the rail: the sessions sheet (decision AX); null leaves it a label.
  final VoidCallback? onSessions;
  final VoidCallback? onHosts;
  final VoidCallback onSettings;
  final VoidCallback onRetry;
  final VoidCallback onPairAgain;

  /// A workspace the Home menu just made; its row settles from the tile colour once.
  final String? freshWorkspace;

  /// Voice mode (decision AS); null draws no glyph at all.
  final VoiceSession? voice;

  /// A channel row's swipe left into its channel (decision BU); null leaves rows to their taps and holds.
  final ChannelSwipe? channelSwipe;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  /// How long the gateway may be down while the engine still rides it out. The
  /// engine relinks for its own `linkBudget` (30 s) and stops voice itself; this
  /// only catches a gateway that stays down without the audio link noticing.
  static const _voiceGrace = Duration(seconds: 30);

  VoicePhase _phase = VoicePhase.off;
  String? _about;
  VoiceLight? _light;
  int _mentions = 0;

  /// Voice was already asked to stop for this session, so the link dropping
  /// again on the way down does not ask twice.
  bool _stopped = false;

  Timer? _grace;

  AppState get _state => widget.state;

  bool get _stale =>
      _state.connection == Connection.offline || _state.connection == Connection.reconnecting;

  /// Offline, reconnecting, or a host that never named a herdr session: there is
  /// nothing for voice to hear or act on, so the glyph is disabled.
  /// Down, the glyph still turns a running voice off (it rides the drop out
  /// for a while), but never on.
  bool get _voiceEnabled => !_down(_state) || _phase != VoicePhase.off;

  @override
  void initState() {
    super.initState();
    _listen();
  }

  @override
  void didUpdateWidget(HomeScreen old) {
    super.didUpdateWidget(old);
    if (old.voice != widget.voice) {
      old.voice?.removeListener(_onVoice);
      _listen();
    }
    if (_down(old.state) != _down(widget.state)) {
      if (_down(widget.state)) {
        _armGrace();
      } else {
        _grace?.cancel();
        _grace = null;
        _stopped = false;
      }
    }
  }

  @override
  void dispose() {
    _grace?.cancel();
    widget.voice?.removeListener(_onVoice);
    super.dispose();
  }

  bool _down(AppState state) => state.connection != Connection.live || !state.fleetKnown;

  void _listen() {
    final voice = widget.voice;
    if (voice == null) return;
    _phase = voice.phase;
    _about = voice.about;
    voice.addListener(_onVoice);
    if (_down(_state) && _phase != VoicePhase.off) _armGrace();
  }

  void _onVoice() {
    final voice = widget.voice;
    if (voice == null) return;
    setState(() {
      _phase = voice.phase;
      if (voice.phase != VoicePhase.off) _stopped = false;
      final about = voice.about;
      if (about != _about) {
        _about = about;
        _light = voiceLightOf(_state, about, ++_mentions) ?? _light;
      }
    });
    if (_phase == VoicePhase.off) {
      _grace?.cancel();
      _grace = null;
    } else if (_down(_state)) {
      _armGrace();
    }
  }

  /// Voice keeps running through a dropped gateway: the engine holds the
  /// session for its link budget, and a tunnel or a carrier flip is not a
  /// reason to lose the mic. Only a gateway still down after that ends it.
  void _armGrace() {
    if (_grace != null || widget.voice == null || _phase == VoicePhase.off) return;
    _grace = Timer(_voiceGrace, () {
      _grace = null;
      if (_down(_state)) _stopVoice();
    });
  }

  /// Voice off from the glyph: on while it is off or coming up, off after.
  void _toggle() {
    final voice = widget.voice;
    if (voice == null) return;
    if (voice.phase == VoicePhase.off) {
      unawaited(voice.turnOn());
    } else {
      _stopVoice();
    }
  }

  void _stopVoice() {
    final voice = widget.voice;
    if (voice == null || _stopped) return;
    _stopped = true;
    unawaited(voice.turnOff());
  }

  @override
  Widget build(BuildContext context) {
    final state = _state;
    final showFoot = state.connection == Connection.offline;
    final ready = state.connection == Connection.live
        ? readyQueue(state, priority: widget.priority)
        : const <Pane>[];
    final onNext = widget.onNext;
    final voice = widget.voice;
    return ColoredBox(
      color: AtColors.bg,
      // A docked pane takes its column from the screen, and a medium window
      // draws one column, rail and foot included (decision BD).
      child: AtPaneSeat(
        child: AtColumn(
        child: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _Rail(state: state, onSessions: widget.onSessions, onHosts: widget.onHosts, onSettings: widget.onSettings),
            Expanded(
              // The glyph and the band float over the rows, anchored to the top
              // of the foot: 16px above whatever it holds, and on it (decision
              // AS). One surface owns both, because voice's edge brings them in
              // and takes them away together (decisions AT, AV).
              child: Stack(
                children: [
                  Positioned.fill(
                    child: HoldSpace(
                      // herdr not reachable at all: there is no session to add a workspace to
                      enabled: state.hasFleet || state.connection == Connection.live && state.fleetKnown,
                      onOpen: widget.onHomeMenu,
                      child: SingleChildScrollView(
                        padding: EdgeInsets.only(top: 18, bottom: voice == null ? 24 : 88),
                        child: _body(_light),
                      ),
                    ),
                  ),
                  if (voice != null)
                    Positioned.fill(
                      child: VoiceSurface(
                        phase: _phase,
                        level: voice.level,
                        enabled: _voiceEnabled,
                        onTap: _toggle,
                      ),
                    ),
                ],
              ),
            ),
            if (ready.isNotEmpty && onNext != null) _NextFoot(queue: ready, onNext: onNext),
            if (showFoot)
              Container(
                decoration: const BoxDecoration(
                  border: Border(top: BorderSide(color: AtColors.line)),
                ),
                padding: const EdgeInsets.fromLTRB(AtSpace.edgeHome, 12, AtSpace.edgeHome, 20),
                child: Row(
                  children: [
                    Expanded(child: AtButton(label: 'Pair again', look: ButtonLook.ghost, onPressed: widget.onPairAgain)),
                    const SizedBox(width: AtSpace.space2),
                    Expanded(child: AtButton(label: 'Retry now', look: ButtonLook.ghost, onPressed: widget.onRetry)),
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

  Widget _body(VoiceLight? light) {
    final state = _state;
    if (!state.hasFleet) {
      // Before the first fleet there is nothing true to say yet; the rail already names the host.
      if (state.connection == Connection.connecting) return const SizedBox.shrink();
      if (state.connection == Connection.live) {
        return state.fleetKnown ? _Empty(session: state.session) : const SizedBox.shrink();
      }
      return _Unreachable(host: state.host, session: state.session);
    }
    final projects = projectsOf(state);
    final numbers = agentNumbers(state);
    final nudged = widget.channelSwipe?.nudge ?? false ? _firstChannel(projects) : null;
    final children = <Widget>[
      if (_stale)
        Padding(
          padding: const EdgeInsets.fromLTRB(AtSpace.edgeHome, 0, AtSpace.edgeHome, 12),
          child: Lbl(state.connection == Connection.offline ? 'last seen just now' : 'last seen just now'),
        ),
      for (var i = 0; i < projects.length; i++)
        _ProjectBlock(
          project: projects[i],
          state: state,
          numbers: numbers,
          labels: widget.settings.labelsOn,
          stale: _stale,
          last: i == projects.length - 1,
          onOpenAgent: widget.onOpenAgent,
          onOpenWorkspace: widget.onOpenWorkspace,
          onOpenDrawer: widget.onOpenDrawer,
          onAgentMenu: widget.onAgentMenu,
          fresh: widget.freshWorkspace,
          priority: widget.priority,
          light: light,
          swipe: widget.channelSwipe,
          nudged: nudged,
        ),
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children);
  }
}

/// The first row that has a channel, which shows the swipe once.
String? _firstChannel(List<Project> projects) {
  for (final project in projects) {
    for (final workspace in [?project.main, ...project.trees]) {
      if (workspace.channel != null) return workspace.id;
    }
  }
  return null;
}

class _Rail extends StatelessWidget {
  const _Rail({required this.state, required this.onSessions, required this.onHosts, required this.onSettings});

  final AppState state;
  final VoidCallback? onSessions;
  final VoidCallback? onHosts;
  final VoidCallback onSettings;

  @override
  Widget build(BuildContext context) {
    final trouble = state.connection == Connection.offline || state.connection == Connection.reconnecting;
    final Widget host;
    if (state.connection == Connection.offline) {
      host = Text('// offline', style: AtText.label.copyWith(color: AtColors.ink));
    } else if (state.connection == Connection.reconnecting) {
      host = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const StatusDot(hollow: true),
          const SizedBox(width: 6),
          Text('// reconnecting …', style: AtText.label.copyWith(color: AtColors.ink)),
        ],
      );
    } else {
      host = Text(
        '// ${state.host}',
        style: AtText.label.copyWith(color: AtColors.accText),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(AtSpace.edgeHome, 12, 8, 0),
      child: Row(
        children: [
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: Semantics(
                button: onHosts != null,
                label: 'Host ${state.host}, switch host',
                onTap: onHosts,
                child: Pressable(
                  onTap: onHosts,
                  child: SizedBox(
                    height: 44,
                    child: Align(
                      alignment: Alignment.centerLeft,
                      widthFactor: 1,
                      child: host,
                    ),
                  ),
                ),
              ),
            ),
          ),
          Semantics(
            button: true,
            label: 'Session ${state.session}, switch session',
            excludeSemantics: true,
            child: SizedBox(
              height: 44,
              child: Pressable(
                onTap: onSessions,
                // left only: the label keeps its place against the settings control
                child: Padding(
                  padding: const EdgeInsets.only(left: 12),
                  child: Center(
                    widthFactor: 1,
                    child: Text(
                      '[ ${state.session} ]',
                      style: AtText.label.copyWith(color: trouble ? AtColors.ink : AtColors.mu),
                    ),
                  ),
                ),
              ),
            ),
          ),
          SizedBox(
            width: 44,
            height: 44,
            child: Pressable(
              onTap: onSettings,
              child: const Center(child: Glyph(GlyphShape.settings, size: 18, color: AtColors.mu)),
            ),
          ),
        ],
      ),
    );
  }
}

/// Home's foot when agents wait on you (decision AG): how many, what kind, and
/// one way in. Drawn only when the queue has someone in it.
class _NextFoot extends StatelessWidget {
  const _NextFoot({required this.queue, required this.onNext});

  final List<Pane> queue;
  final ValueChanged<Pane> onNext;

  @override
  Widget build(BuildContext context) {
    final needs = queue.where((p) => p.shown == AgentStatus.blocked).length;
    final finished = queue.length - needs;
    final words = [
      if (needs > 0) '$needs need${needs == 1 ? 's' : ''} you',
      if (finished > 0) '$finished finished',
    ].join(' · ');
    return Container(
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: AtColors.line)),
      ),
      padding: const EdgeInsets.fromLTRB(AtSpace.edgeHome, 14, AtSpace.edgeHome, 20),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text('${queue.length} ready', style: AtText.title.copyWith(fontSize: 24, height: 1.1)),
                const SizedBox(height: 4),
                Lbl(words),
              ],
            ),
          ),
          const SizedBox(width: 12),
          SizedBox(width: 120, child: AtButton(label: 'Next', onPressed: () => onNext(queue.first))),
        ],
      ),
    );
  }
}

class _ProjectBlock extends StatelessWidget {
  const _ProjectBlock({
    required this.project,
    required this.state,
    required this.numbers,
    required this.labels,
    required this.stale,
    required this.last,
    required this.onOpenAgent,
    required this.onOpenWorkspace,
    required this.onAgentMenu,
    this.onOpenDrawer,
    this.fresh,
    this.priority = const {},
    this.light,
    this.swipe,
    this.nudged,
  });

  final Project project;
  final String? fresh;
  final Set<String> priority;
  final AppState state;
  final Map<String, String> numbers;
  final bool labels;
  final bool stale;
  final bool last;
  final ValueChanged<Pane> onOpenAgent;
  final ValueChanged<Workspace> onOpenWorkspace;
  final ValueChanged<Workspace>? onOpenDrawer;
  final ValueChanged<Pane> onAgentMenu;

  /// The row voice last named (decision AS), lit once per mention.
  final VoiceLight? light;
  final ChannelSwipe? swipe;

  /// The workspace whose row nudges once.
  final String? nudged;

  @override
  Widget build(BuildContext context) {
    final main = project.main;
    final trees = project.trees;
    return Container(
      decoration: BoxDecoration(
        border: Border(
          top: const BorderSide(color: AtColors.line),
          bottom: last ? const BorderSide(color: AtColors.line) : BorderSide.none,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (main != null)
            _WorkspaceRow(
              fresh: main.id == fresh,
              workspace: main,
              state: state,
              numbers: numbers,
              labels: labels,
              stale: stale,
              onOpenAgent: onOpenAgent,
              onOpenWorkspace: onOpenWorkspace,
              onOpenDrawer: onOpenDrawer,
              onAgentMenu: onAgentMenu,
              priority: isPriority(priority, main),
              light: light,
              swipe: swipe,
              nudge: nudged == main.id,
            )
          else
            SizedBox(
              height: AtSizes.rowMin,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: AtSpace.edgeHome),
                child: Row(
                  children: [
                    SizedBox(
                      width: 84,
                      child: Text(project.head, style: AtText.ui.copyWith(color: AtColors.mu)),
                    ),
                    const SizedBox(width: 8),
                    Lbl('project'),
                  ],
                ),
              ),
            ),
          if (trees.isNotEmpty)
            Container(
              margin: const EdgeInsets.only(left: AtSpace.edgeHome, bottom: 10),
              decoration: const BoxDecoration(
                border: Border(left: BorderSide(color: AtColors.line)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final tree in trees)
                    _WorkspaceRow(
                      fresh: tree.id == fresh,
                      workspace: tree,
                      state: state,
                      numbers: numbers,
                      labels: labels,
                      stale: stale,
                      onOpenAgent: onOpenAgent,
                      onOpenWorkspace: onOpenWorkspace,
                      onOpenDrawer: onOpenDrawer,
                      onAgentMenu: onAgentMenu,
                      priority: isPriority(priority, tree),
                      indent: true,
                      light: light,
                      swipe: swipe,
                      nudge: nudged == tree.id,
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _WorkspaceRow extends StatelessWidget {
  const _WorkspaceRow({
    required this.workspace,
    required this.state,
    required this.numbers,
    required this.labels,
    required this.stale,
    required this.onOpenAgent,
    required this.onOpenWorkspace,
    required this.onAgentMenu,
    this.onOpenDrawer,
    this.indent = false,
    this.fresh = false,
    this.priority = false,
    this.light,
    this.swipe,
    this.nudge = false,
  });

  final Workspace workspace;
  final AppState state;
  final Map<String, String> numbers;
  final bool labels;
  final bool stale;
  final ValueChanged<Pane> onOpenAgent;
  final ValueChanged<Workspace> onOpenWorkspace;
  final ValueChanged<Workspace>? onOpenDrawer;
  final ValueChanged<Pane> onAgentMenu;
  final bool indent;
  final bool fresh;
  final bool priority;

  /// The row voice last named (decision AS); the same light a new row takes.
  final VoiceLight? light;
  final ChannelSwipe? swipe;
  final bool nudge;

  @override
  Widget build(BuildContext context) => _swipeable(context, _lit());

  Widget _lit() {
    final spoken = light;
    // A worker the lead started joining this workspace lights its row once
    // (decision BG, on AE's light); it is already on screen, so it keeps its place.
    final join = joiningRow(state, workspace);
    if (fresh) {
      // a worktree's row sits behind its project's hairline; its light still reaches the screen's edge
      return RowLight(
        key: ValueKey('fresh-${workspace.id}'),
        reachLeft: indent ? AtSpace.edgeHome + 1 : 0,
        builder: _row,
      );
    }
    if (spoken != null && spoken.workspace == workspace.id) {
      return RowLight(
        key: ValueKey('voice-${spoken.stamp}-${workspace.id}'),
        reachLeft: indent ? AtSpace.edgeHome + 1 : 0,
        builder: _row,
      );
    }
    final at = join;
    if (at != null) {
      return RowLight(
        key: ValueKey('join-${workspace.id}-${at.millisecondsSinceEpoch}'),
        reachLeft: indent ? AtSpace.edgeHome + 1 : 0,
        reveal: false,
        builder: _row,
      );
    }
    return _row(0);
  }

  /// [light] runs 0 → 1 → 0 while a new row lights up (decision AE).
  Widget _row(double light) {
    final agents = agentsOf(workspace);
    final shells = shellCount(workspace);
    final quiet = agents.isEmpty ||
        agents.every((p) => p.shown == AgentStatus.idle);
    final meta = [
      if (agents.isNotEmpty) '${agents.length} agent${agents.length == 1 ? '' : 's'}',
      if (shells > 0) '$shells shell${shells == 1 ? '' : 's'}',
    ].join(' · ');
    final drawer = onOpenDrawer;
    final open = drawer == null ? null : () => drawer(workspace);
    // Past three tiles the row keeps two and counts the rest; needs-you sorts first, so it never folds.
    final fold = agents.length + (shells > 0 ? 1 : 0) > _foldPast;
    final shown = fold ? agents.take(_foldPast - 1) : agents;

    final row = HoldRow(
      onOpen: () => onOpenWorkspace(workspace),
      onTap: open,
      // a minimum, not a height: labels under the tiles grow the row instead of spilling into the next
      child: ConstrainedBox(
      constraints: BoxConstraints(minHeight: indent ? 56 : AtSizes.rowMin),
      child: Padding(
        padding: indent
            ? const EdgeInsets.fromLTRB(12, 8, AtSpace.edgeHome, 8)
            : const EdgeInsets.symmetric(horizontal: AtSpace.edgeHome, vertical: 12),
        child: Row(
          children: [
            HoldName(
              label: [workspace.label, if (priority) 'priority', if (meta.isNotEmpty) meta].join(', '),
              onOpen: () => onOpenWorkspace(workspace),
              onTap: open,
              pressWithRow: true,
              child: SizedBox(
                width: indent ? 72 : 84,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(
                          child: Text(
                            workspace.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: AtText.ui.copyWith(
                              color: Color.lerp(quiet || stale ? AtColors.mu : AtColors.ink, AtColors.ink, light),
                            ),
                          ),
                        ),
                        if (priority) const PriorityMark(),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Lbl(meta, maxLines: 1),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _Tiles(
                children: [
                  for (final pane in shown)
                    _AgentTileSlot(
                      pane: pane,
                      number: numbers[pane.id] ?? '01',
                      labels: labels,
                      stale: stale,
                      onTap: () => onOpenAgent(pane),
                      onHold: () => onAgentMenu(pane),
                    ),
                  if (fold)
                    _MoreTile(
                      count: agents.length - shown.length + shells,
                      workspace: workspace.label,
                      labels: labels,
                      onTap: open,
                      onHold: () => onOpenWorkspace(workspace),
                    )
                  else if (shells > 0)
                    _ShellTile(count: shells, labels: labels),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
    );
    return row;
  }

  /// Decision BU: a row with a channel carries it in under a swipe left, a
  /// screen reader gets `Open channel`, and the first one nudges once.
  Widget _swipeable(BuildContext context, Widget row) {
    final into = swipe;
    if (into == null || workspace.channel == null) return row;
    final nudging = nudge && MediaQuery.sizeOf(context).width < atMediumMin;
    return Semantics(
      customSemanticsActions: {const CustomSemanticsAction(label: 'Open channel'): () => into.open(workspace)},
      child: SurfaceZone(
        dir: -1,
        begin: () => into.begin(workspace),
        child: nudging ? RowNudge(onNudged: into.onNudged, child: row) : row,
      ),
    );
  }

  static const _foldPast = 3;
}

/// At most three tiles, right-aligned; the row folds the rest into `+N`.
class _Tiles extends StatelessWidget {
  const _Tiles({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) =>
      Wrap(alignment: WrapAlignment.end, spacing: 6, runSpacing: 6, children: children);
}

/// The agents and shells a row has no room for, as one hairline tile. It
/// opens the drawer like the rest of the row, but presses itself in.
class _MoreTile extends StatelessWidget {
  const _MoreTile({
    required this.count,
    required this.workspace,
    required this.labels,
    required this.onTap,
    required this.onHold,
  });

  final int count;
  final String workspace;
  final bool labels;
  final VoidCallback? onTap;
  final VoidCallback onHold;

  @override
  Widget build(BuildContext context) => HoldName(
        label: '$count more in $workspace',
        onOpen: onHold,
        onTap: onTap,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: AtSizes.tileSize,
              height: AtSizes.tileSize,
              alignment: Alignment.center,
              decoration: BoxDecoration(border: Border.all(color: AtColors.line)),
              child: Text('+$count', style: AtText.mono.copyWith(fontSize: 13, color: AtColors.ink, height: 1)),
            ),
            if (labels)
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: SizedBox(
                  width: AtSizes.tileSize,
                  child: Text('more', textAlign: TextAlign.center, style: AtText.micro),
                ),
              ),
          ],
        ),
      );
}

/// A target that opens its menu when held, one haptic tick on open.
///
/// Not [Pressable]: the design's hold is 450 ms, shorter than the platform's
/// long press, so the recognizer is given the duration outright. Without
/// [onTap] a tap does nothing; moving past the slop cancels, so scrolling
/// never opens it.
class HoldName extends StatefulWidget {
  const HoldName({
    required this.label,
    required this.onOpen,
    required this.child,
    this.onTap,
    this.selected,
    this.pressWithRow = false,
    this.ring = false,
    this.focusNode,
    super.key,
  });

  /// The accessible name of the button.
  final String label;
  final VoidCallback onOpen;

  /// A plain tap: an agent icon's sheet, a workspace's drawer.
  final VoidCallback? onTap;

  /// Presses in, too, while the finger is on the rest of its [HoldRow]: the
  /// row's name stands for the row.
  final bool pressWithRow;

  /// Whether this is the pane switcher's current row; null elsewhere.
  final bool? selected;

  /// Draws Home's ring at the finger while the hold fills (decision BS), and
  /// cancels the hold at 10px of movement, so a scroll never opens it.
  final bool ring;

  /// Makes the target a keyboard stop: the context-menu key opens its menu
  /// and Enter or Space taps it. The node is where focus returns to.
  final FocusNode? focusNode;
  final Widget child;

  static const hold = AtMotion.tHold;

  /// Movement that cancels a [ring] hold.
  static const ringSlop = 10.0;

  @override
  State<HoldName> createState() => _HoldNameState();
}

class _HoldNameState extends State<HoldName> with TickerProviderStateMixin {
  bool _down = false;
  Offset? _at;

  /// The finger left its 10px: this hold opens nothing.
  bool _strayed = false;
  late final _fill = AnimationController(vsync: this, duration: HoldName.hold);
  late final _fade = AnimationController(vsync: this, duration: AtMotion.tExit);

  @override
  void dispose() {
    _fill.dispose();
    _fade.dispose();
    super.dispose();
  }

  void _pressed(bool down) {
    if (_down != down) setState(() => _down = down);
  }

  void _ringDown(Offset at) {
    if (!widget.ring) return;
    _fade.value = 0;
    _strayed = false;
    setState(() => _at = at);
    unawaited(_fill.forward(from: 0));
  }

  void _ringCancel() {
    if (!widget.ring || _at == null || _fade.isAnimating) return;
    unawaited(_fill.animateBack(0, duration: AtMotion.tPress, curve: AtMotion.easeOut));
  }

  void _moved(PointerMoveEvent event) {
    final from = _at;
    if (!widget.ring || from == null || _strayed) return;
    final here = (context.findRenderObject() as RenderBox?)?.globalToLocal(event.position);
    if (here != null && (here - from).distance > HoldName.ringSlop) {
      _strayed = true;
      _ringCancel();
    }
  }

  void _fired() {
    _pressed(false);
    if (!_strayed) _open();
  }

  void _open() {
    HapticFeedback.lightImpact();
    if (widget.ring && _at != null) unawaited(_fade.forward(from: 0));
    widget.onOpen();
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.contextMenu) {
      _open();
      return KeyEventResult.handled;
    }
    final tap = widget.onTap;
    if (tap != null && (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.space)) {
      tap();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final row = widget.pressWithRow && _RowPress.of(context);
    final at = _at;
    final target = Listener(
      onPointerMove: _moved,
      child: HoldClaim(
        child: Semantics(
        button: true,
        selected: widget.selected,
        label: widget.label,
        onTap: widget.onTap ?? widget.onOpen,
        onLongPress: widget.onOpen,
        excludeSemantics: true,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            if (widget.onTap != null)
              TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
                TapGestureRecognizer.new,
                (recognizer) => recognizer.onTap = widget.onTap,
              ),
            LongPressGestureRecognizer:
                GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
              () => LongPressGestureRecognizer(duration: HoldName.hold),
              (recognizer) {
                recognizer.onLongPressDown = (details) {
                  _pressed(true);
                  _ringDown(details.localPosition);
                };
                recognizer.onLongPressCancel = () {
                  _pressed(false);
                  _ringCancel();
                };
                recognizer.onLongPressEnd = (_) => _pressed(false);
                recognizer.onLongPress = _fired;
              },
            ),
          },
          child: AnimatedScale(
            scale: _down || row ? 0.97 : 1,
            duration: AtMotion.tPress,
            curve: AtMotion.easeOut,
            child: at == null
                ? widget.child
                : Stack(
                    fit: StackFit.passthrough,
                    clipBehavior: Clip.none,
                    children: [
                      widget.child,
                      Positioned(
                        left: at.dx - holdRingSize / 2,
                        top: at.dy - holdRingSize / 2,
                        child: IgnorePointer(
                          child: ExcludeSemantics(
                            child: AnimatedBuilder(
                              animation: Listenable.merge([_fill, _fade]),
                              builder: (context, _) => HoldRingView(hold: _fill, fade: _fade),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
          ),
        ),
        ),
      ),
      );
    final node = widget.focusNode;
    return node == null ? target : Focus(focusNode: node, onKeyEvent: _key, child: target);
  }
}

/// The rest of a workspace row taps and holds like its name, so the finger
/// need not find the name: a tap opens the drawer, a hold the menu. Tiles
/// claim their own presses; anywhere else, the name presses in.
class HoldRow extends StatefulWidget {
  const HoldRow({required this.onOpen, required this.child, this.onTap, super.key});

  final VoidCallback onOpen;
  final VoidCallback? onTap;
  final Widget child;

  @override
  State<HoldRow> createState() => _HoldRowState();
}

class _HoldRowState extends State<HoldRow> {
  final _down = ValueNotifier<bool>(false);

  /// The finger came down on something in the row that holds for itself.
  bool _claimed = false;

  @override
  void dispose() {
    _down.dispose();
    super.dispose();
  }

  void _pressed(bool down) => _down.value = down;

  @override
  Widget build(BuildContext context) => HoldClaim(
        // Listeners run deepest first, so a claim inside the row is made before this reads it.
        child: Listener(
          onPointerDown: (event) => _claimed = HoldClaim.claimed(event.pointer),
          child: RawGestureDetector(
            behavior: HitTestBehavior.opaque,
            gestures: <Type, GestureRecognizerFactory>{
              if (widget.onTap != null)
                TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
                  TapGestureRecognizer.new,
                  (recognizer) => recognizer.onTap = () {
                    if (!_claimed) widget.onTap?.call();
                  },
                ),
              LongPressGestureRecognizer:
                  GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
                () => LongPressGestureRecognizer(duration: HoldName.hold),
                (recognizer) {
                  recognizer.onLongPressDown = (_) => _pressed(!_claimed);
                  recognizer.onLongPressCancel = () => _pressed(false);
                  recognizer.onLongPressEnd = (_) => _pressed(false);
                  recognizer.onLongPress = () {
                    _pressed(false);
                    if (_claimed) return;
                    HapticFeedback.lightImpact();
                    widget.onOpen();
                  };
                },
              ),
            },
            child: _RowPress(notifier: _down, child: widget.child),
          ),
        ),
      );
}

class _RowPress extends InheritedNotifier<ValueNotifier<bool>> {
  const _RowPress({required super.notifier, required super.child});

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_RowPress>()?.notifier?.value ?? false;
}

class _AgentTileSlot extends StatelessWidget {
  const _AgentTileSlot({
    required this.pane,
    required this.number,
    required this.labels,
    required this.stale,
    required this.onTap,
    required this.onHold,
  });

  final Pane pane;
  final String number;
  final bool labels;
  final bool stale;
  final VoidCallback onTap;
  final VoidCallback onHold;

  @override
  Widget build(BuildContext context) {
    final agent = pane.agent!;
    final name = '${agent.harness.name} $number';
    return HoldName(
      label: '$name, ${stale ? 'last seen ' : ''}${pane.shown!.word}'
          '${!stale && pane.subagents > 0 ? ', ${subagentCount(pane.subagents)}' : ''}',
      onOpen: onHold,
      onTap: onTap,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AgentTile(pane: pane, stale: stale),
          if (labels)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: SizedBox(
                width: AtSizes.tileSize,
                child: Text(
                  agent.harness.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: AtText.micro,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// A 50px square: the agent's logo, and one mark that says what it is doing.
class AgentTile extends StatelessWidget {
  const AgentTile({
    required this.pane,
    this.stale = false,
    this.expanded = false,
    this.size = AtSizes.tileSize,
    this.glyph = AtSizes.glyphSize,
    this.corner = 12,
    this.light = 0,
    super.key,
  });

  final Pane pane;

  /// The workspace drawer draws its tiles at 40 with a 20 logo, the terminal's
  /// next row at 30 with a 16.
  final double size;
  final double glyph;

  /// The blocked corner: 12 on Home and in the drawer, 7 on the next row.
  final double corner;

  /// A worker that just joined takes decision AE's light (decision BG), 0 to 1
  /// and back: the member strip's cell, ink edge and paper tile, all on it.
  final double light;

  /// Without a live connection nothing may claim to be working, finished or waiting.
  final bool stale;
  final bool expanded;

  @override
  Widget build(BuildContext context) {
    final agent = pane.agent;
    final status = stale ? null : pane.shown;
    final blocked = status == AgentStatus.blocked;
    final working = status == AgentStatus.working;
    final done = status == AgentStatus.done && pane.seen == false;
    final ring = expanded
        ? (blocked ? 2.5 : 1.5)
        : (blocked ? 1.0 : (expanded ? 1.5 : 0.0));

    return SizedBox(
      width: size,
      height: size,
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          // Decision AE's light on a worker that just joined (decision BG): a
          // cell of the selected-row surface around the tile, an ink edge with
          // it, and the tile on paper inside — laid into the strip's own gaps,
          // so nothing moves or grows.
          if (light > 0)
            Positioned(
              left: -5,
              top: -5,
              right: -5,
              bottom: -5,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  // A blocked tile keeps its own yellow; only the ink edge lights.
                  color: blocked ? null : AtColors.tile.withValues(alpha: light),
                  border: Border.all(color: AtColors.ink.withValues(alpha: light)),
                ),
              ),
            ),
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: blocked
                    ? AtColors.need
                    : Color.lerp(AtColors.tile, AtColors.paper, light),
                border: blocked
                    ? Border.all(color: AtColors.needInk)
                    : (ring > 1 ? Border.all(color: AtColors.ink, width: ring) : null),
              ),
              child: Center(
                child: AgentLogo(
                  agent?.harness.name ?? 'shell',
                  size: glyph,
                  color: blocked
                      ? AtColors.needInk
                      : (stale || status == AgentStatus.idle ? AtColors.mu : AtColors.ink),
                ),
              ),
            ),
          ),
          if (blocked)
            Positioned(
              left: 0,
              bottom: 0,
              child: CustomPaint(
                size: Size.square(corner),
                painter: _CornerPainter(),
              ),
            ),
          if (working) const Positioned(top: 5, right: 5, child: StatusDot(color: AtColors.stWorking)),
          if (done)
            Positioned(
              top: 3,
              right: 4,
              child: Text(
                '✓',
                style: AtText.mono.copyWith(
                  fontSize: 10,
                  fontWeight: FontWeight.w700,
                  color: AtColors.stDone,
                  height: 1,
                ),
              ),
            ),
          // Decision X: its subagents, in the tile's free corner, in the working blue.
          if (!stale && pane.subagents > 0)
            Positioned(
              right: 3,
              bottom: 3,
              child: Container(
                constraints: const BoxConstraints(minWidth: 13),
                height: 13,
                padding: const EdgeInsets.symmetric(horizontal: 2),
                alignment: Alignment.center,
                color: AtColors.stWorking,
                child: Text(
                  '${pane.subagents}',
                  style: AtText.mono.copyWith(
                    fontSize: 9,
                    fontWeight: FontWeight.w600,
                    color: AtColors.paper,
                    height: 1,
                  ),
                ),
              ),
            ),
          if (expanded && ring <= 1)
            Positioned.fill(
              child: IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(border: Border.all(color: AtColors.ink, width: 1.5)),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _CornerPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..moveTo(0, 0)
      ..lineTo(0, size.height)
      ..lineTo(size.width, size.height)
      ..close();
    canvas.drawPath(path, Paint()..color = AtColors.needInk);
  }

  @override
  bool shouldRepaint(CustomPainter old) => false;
}

class _ShellTile extends StatelessWidget {
  const _ShellTile({required this.count, required this.labels});

  final int count;
  final bool labels;

  @override
  Widget build(BuildContext context) => Semantics(
        label: '$count shell${count == 1 ? '' : 's'}',
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: AtSizes.tileSize,
              height: AtSizes.tileSize,
              decoration: BoxDecoration(border: Border.all(color: AtColors.line)),
              child: const Center(
                child: Glyph(GlyphShape.shell, size: AtSizes.glyphSize, color: AtColors.dim),
              ),
            ),
            if (labels)
              Padding(
                padding: const EdgeInsets.only(top: 3),
                child: SizedBox(
                  width: AtSizes.tileSize,
                  child: Text('$count sh', textAlign: TextAlign.center, style: AtText.micro),
                ),
              ),
          ],
        ),
      );
}

class _Empty extends StatelessWidget {
  const _Empty({required this.session});

  final String session;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 22, AtSpace.edgeSheet, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Lbl('// herdr · running'),
            const SizedBox(height: 12),
            Text('No workspaces in [ $session ]', style: AtText.display),
            const SizedBox(height: 12),
            Text('Start one in a folder you used before.', style: AtText.bodySoft),
            const SizedBox(height: 24),
            CodeTile('herdr --session $session workspace create --cwd <folder>'),
          ],
        ),
      );
}

class _Unreachable extends StatelessWidget {
  const _Unreachable({required this.host, required this.session});

  final String host;
  final String session;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 22, AtSpace.edgeSheet, 24),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Lbl('// herdr'),
            const SizedBox(height: 12),
            Text('[ $session ] not running', style: AtText.display),
            const SizedBox(height: 12),
            Text(
              '$host answers, but herdr has no session called $session. Start it, then retry.',
              style: AtText.bodySoft,
            ),
            const SizedBox(height: 24),
            CodeTile('herdr --session $session server'),
          ],
        ),
      );
}

/// A new workspace's or worktree's row lights up once (decision AE): the
/// selected-row surface fills the whole row, edge to edge, while the name goes
/// to ink, then both settle back. Colour only, so nothing on Home moves, and
/// reduced motion keeps it. The row is scrolled into view first.
class RowLight extends StatelessWidget {
  const RowLight({
    required this.builder,
    this.reachLeft = 0,
    this.reveal = true,
    super.key,
  });

  /// Builds the row for a light from 0 (as any row) to 1 (lit).
  final Widget Function(double light) builder;

  /// How far the light reaches left of the row, to the screen's edge.
  final double reachLeft;

  /// Scrolls the row into view as it lights; a row already on screen — a
  /// worker joining, where nothing moves (decision BG) — keeps its place.
  final bool reveal;

  /// The whole light, from the row appearing to it settling.
  static const duration = aeLight;

  @override
  Widget build(BuildContext context) => LightOnce(
        reveal: reveal,
        builder: (light) => Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned(
              left: -reachLeft,
              top: 0,
              right: 0,
              bottom: 0,
              child: ColoredBox(color: AtColors.tile.withValues(alpha: light)),
            ),
            builder(light),
          ],
        ),
      );
}

/// Holding empty space on Home for 450 ms opens the Home menu (decision AA).
///
/// Workspace rows and agent icons hold for their own menus; they sit deeper and their
/// timers start first, so they win. Empty space has nothing to press in, so a
/// ring at the finger shows the hold: it waits 120 ms (a tap or the start of a
/// scroll never shows it), then fills linearly, because time passes linearly.
/// Letting go early, or moving past the touch slop, snaps it back in 120 ms.
class HoldSpace extends StatefulWidget {
  const HoldSpace({
    required this.child,
    required this.onOpen,
    this.enabled = true,
    super.key,
  });

  final Widget child;
  final VoidCallback onOpen;
  final bool enabled;

  @override
  State<HoldSpace> createState() => _HoldSpaceState();
}

class _HoldSpaceState extends State<HoldSpace> with TickerProviderStateMixin {
  late final _hold = AnimationController(vsync: this, duration: HoldName.hold);
  late final _fade = AnimationController(vsync: this, duration: AtMotion.tExit);
  Offset? _at;

  /// The finger came down on something that holds for its own menu.
  bool _claimed = false;

  @override
  void dispose() {
    _hold.dispose();
    _fade.dispose();
    super.dispose();
  }

  void _down(Offset at) {
    _fade.value = 0;
    setState(() => _at = at);
    _hold.duration = HoldName.hold;
    _hold.forward(from: 0);
  }

  void _cancel() {
    if (_at == null || _fade.isAnimating) return;
    _hold.animateBack(0, duration: AtMotion.tPress, curve: AtMotion.easeOut);
  }

  void _fire() {
    if (_claimed) return;
    _fade.forward(from: 0);
    HapticFeedback.lightImpact();
    widget.onOpen();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.enabled) return widget.child;
    final at = _at;
    return Semantics(
      customSemanticsActions: {const CustomSemanticsAction(label: 'Home menu'): widget.onOpen},
      // Listeners run deepest first, so a claim below is already made when this one reads it.
      child: Listener(
        onPointerDown: (event) => _claimed = HoldClaim.claimed(event.pointer),
        child: RawGestureDetector(
        behavior: HitTestBehavior.opaque,
        gestures: <Type, GestureRecognizerFactory>{
          LongPressGestureRecognizer: GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
            () => LongPressGestureRecognizer(duration: HoldName.hold),
            (recognizer) {
              recognizer.onLongPressDown = (details) => _down(details.localPosition);
              recognizer.onLongPressCancel = _cancel;
              recognizer.onLongPress = _fire;
            },
          ),
        },
        child: Stack(
          children: [
            Positioned.fill(child: widget.child),
            if (at != null)
              Positioned(
                left: at.dx - holdRingSize / 2,
                top: at.dy - holdRingSize / 2,
                child: IgnorePointer(
                  child: ExcludeSemantics(
                    child: AnimatedBuilder(
                      animation: Listenable.merge([_hold, _fade]),
                      builder: (context, _) => HoldRingView(hold: _hold, fade: _fade, claimed: _claimed),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
      ),
    );
  }
}

/// Marks a press as taken by something that holds for its own menu (a name,
/// an agent icon) or scrolls sideways (the tile strip), so [HoldSpace] around
/// it neither shows its ring nor opens the Home menu.
class HoldClaim extends StatelessWidget {
  const HoldClaim({required this.child, super.key});

  final Widget child;

  static int? _pointer;

  static bool claimed(int pointer) => _pointer == pointer;

  @override
  Widget build(BuildContext context) => Listener(
        onPointerDown: (event) => _pointer = event.pointer,
        child: child,
      );
}
