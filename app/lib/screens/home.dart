/// Home on the group model (decisions CH, CI): one row per workspace, its
/// goals in one line, its agents as a count.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../design/glass.dart';
import '../design/style.dart';
import '../design/layout.dart';
import '../design/motion.dart';
import '../design/pane.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import '../voice/voice_session.dart';
import 'hold.dart';
import 'hold_ring.dart';
import 'home_row.dart';
import 'voice_glyph.dart';

export 'hold.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    required this.state,
    required this.onOpenWorkspace,
    required this.onWorkspaceMenu,
    required this.onOpenQuestion,
    required this.onOpenAgent,
    required this.onHomeMenu,
    required this.onSettings,
    required this.onRetry,
    required this.onPairAgain,
    this.onSessions,
    this.onHosts,
    this.freshWorkspace,
    this.voice,
    super.key,
  });

  final AppState state;

  /// Taps a workspace row.
  final ValueChanged<Workspace> onOpenWorkspace;

  /// Holds a workspace row: the workspace menu for that row.
  final ValueChanged<Workspace> onWorkspaceMenu;

  /// Taps a row's yellow square: the task of a workspace's goals whose
  /// question is the oldest.
  final void Function(Workspace workspace, String task) onOpenQuestion;

  /// Taps the yellow square of a row where no goal asks: the waiting agent,
  /// asking on its own screen or held on a task of no goal.
  final ValueChanged<Pane> onOpenAgent;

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
    final offline = state.connection == Connection.offline;
    final voice = widget.voice;
    final projects = projectsOf(state);
    final facts = workspaceFacts(projects);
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
                        child: _body(projects, facts, _light),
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
            if (offline)
              Container(
                decoration: BoxDecoration(
                  border: Border(top: BorderSide(color: AtColors.line)),
                ),
                padding: EdgeInsets.fromLTRB(
                  AtSpace.edgeHome,
                  12,
                  AtSpace.edgeHome,
                  AtSpace.space5 + MediaQuery.paddingOf(context).bottom,
                ),
                child: ButtonPair(
                  first: AtButton(label: 'Pair again', look: ButtonLook.ghost, onPressed: widget.onPairAgain),
                  second: AtButton(label: 'Retry', look: ButtonLook.ghost, onPressed: widget.onRetry),
                ),
              )
            else
              _NeedFoot(
                goals: _down(state) ? 0 : goalsNeedingYou(state.workspaces),
                // without a fleet, or away from devbox, neither claim can be made
                silent: _down(state) || facts.values.any((row) => row.waiting.isNotEmpty),
              ),
          ],
        ),
      ),
      ),
      ),
    );
  }

  Widget _body(List<Project> projects, Map<String, WorkspaceFacts> facts, VoiceLight? light) {
    final state = _state;
    if (!state.hasFleet) {
      // Before the first fleet there is nothing true to say yet; the rail already names the host.
      if (state.connection == Connection.connecting) return const SizedBox.shrink();
      if (state.connection == Connection.live) {
        return state.fleetKnown ? _Empty(session: state.session) : const SizedBox.shrink();
      }
      return _Unreachable(host: state.host, session: state.session);
    }
    final children = <Widget>[
      if (_stale)
        const Padding(
          padding: EdgeInsets.fromLTRB(AtSpace.edgeHome, 0, AtSpace.edgeHome, 12),
          child: Lbl('last seen just now'),
        ),
      for (var i = 0; i < projects.length; i++)
        _ProjectBlock(
          project: projects[i],
          state: state,
          facts: facts,
          stale: _stale,
          last: i == projects.length - 1,
          onOpenWorkspace: widget.onOpenWorkspace,
          onWorkspaceMenu: widget.onWorkspaceMenu,
          onOpenQuestion: widget.onOpenQuestion,
          onOpenAgent: widget.onOpenAgent,
          fresh: widget.freshWorkspace,
          light: light,
        ),
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children);
  }
}

/// `1 goal needs you`, `// nothing needs you`. With nothing it can truly say
/// (no fleet yet, away from devbox, or an agent waiting outside every goal) the
/// line is empty and keeps its place, so voice above it never moves.
class _NeedFoot extends StatelessWidget {
  const _NeedFoot({required this.goals, required this.silent});

  final int goals;

  /// Whether `nothing needs you` cannot be said.
  final bool silent;

  @override
  Widget build(BuildContext context) => Padding(
        padding: EdgeInsets.fromLTRB(
          AtSpace.edgeHome,
          AtSpace.space4,
          AtSpace.edgeHome,
          AtSpace.space5 + MediaQuery.paddingOf(context).bottom,
        ),
        child: Row(
          children: [
            if (goals > 0) ...[const StatusDot(blocked: true), const SizedBox(width: AtSpace.space2)],
            Flexible(
              child: Lbl(switch (goals) {
                0 => silent ? ' ' : '// nothing needs you',
                1 => '1 goal needs you',
                _ => '$goals goals need you',
              }),
            ),
          ],
        ),
      );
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
      host = Text('// offline', maxLines: 1, overflow: TextOverflow.ellipsis, style: AtText.label.copyWith(color: AtColors.ink));
    } else if (state.connection == Connection.reconnecting) {
      host = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const StatusDot(hollow: true, ringWidth: 2),
          const SizedBox(width: 6),
          Flexible(
            child: Text('// reconnecting …', maxLines: 1, overflow: TextOverflow.ellipsis, style: AtText.label.copyWith(color: AtColors.ink)),
          ),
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
      child: LayoutBuilder(builder: (context, box) {
        // The host and the session share what Settings leaves. A long host name
        // keeps a third; `// offline` keeps all it needs.
        final shared = math.max(0.0, box.maxWidth - AtSizes.hit);
        final sessionMost = switch (state.connection) {
          Connection.offline => math.max(shared * 0.25, shared - lineWidth(context, '// offline', AtText.label)),
          Connection.reconnecting => shared * 0.25,
          _ => shared * 0.65,
        };
        return Row(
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
              onTap: onSessions,
              excludeSemantics: true,
              // A long session name is cut before it can push Settings off the rail.
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: sessionMost),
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
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AtText.label.copyWith(color: trouble ? AtColors.ink : AtColors.mu),
                        ),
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
                child: Center(child: Glyph(GlyphShape.settings, size: 18, color: AtColors.mu)),
              ),
            ),
          ],
        );
      }),
    );
  }
}

class _ProjectBlock extends StatelessWidget {
  const _ProjectBlock({
    required this.project,
    required this.state,
    required this.facts,
    required this.stale,
    required this.last,
    required this.onOpenWorkspace,
    required this.onWorkspaceMenu,
    required this.onOpenQuestion,
    required this.onOpenAgent,
    this.fresh,
    this.light,
  });

  final Project project;
  final String? fresh;
  final AppState state;
  final Map<String, WorkspaceFacts> facts;
  final bool stale;
  final bool last;
  final ValueChanged<Workspace> onOpenWorkspace;
  final ValueChanged<Workspace> onWorkspaceMenu;
  final void Function(Workspace workspace, String task) onOpenQuestion;
  final ValueChanged<Pane> onOpenAgent;

  /// The row voice last named (decision AS), lit once per mention.
  final VoiceLight? light;

  @override
  Widget build(BuildContext context) {
    final main = project.main;
    final trees = project.trees;
    final radius = BorderRadius.circular(AtGlassRadii.card);
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      decoration: BoxDecoration(
        color: AtGlassTokens.tonalSurface(),
        borderRadius: radius,
        border: Border.all(color: AtGlassTokens.border()),
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (main != null)
              _row(main)
            else
              SizedBox(
                height: AtSizes.rowMin,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: AtSpace.edgeHome),
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          project.head,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AtText.ui.copyWith(color: AtColors.mu),
                        ),
                      ),
                      const SizedBox(width: AtSpace.space2),
                      const Lbl('project'),
                    ],
                  ),
                ),
              ),
            if (trees.isNotEmpty)
              Container(
                margin: const EdgeInsets.only(left: AtSpace.edgeHome, bottom: 10),
                decoration: BoxDecoration(
                  border: Border(left: BorderSide(color: AtColors.line)),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [for (final tree in trees) _row(tree, indent: true)],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _row(Workspace workspace, {bool indent = false}) => _WorkspaceRow(
        key: ValueKey('row-${workspace.id}'),
        workspace: workspace,
        facts: facts[workspace.id],
        state: state,
        stale: stale,
        indent: indent,
        fresh: workspace.id == fresh,
        light: light,
        onOpen: () => onOpenWorkspace(workspace),
        onHold: () => onWorkspaceMenu(workspace),
        onOpenQuestion: (task) => onOpenQuestion(workspace, task),
        onOpenAgent: onOpenAgent,
      );
}

class _WorkspaceRow extends StatelessWidget {
  const _WorkspaceRow({
    required this.workspace,
    required this.facts,
    required this.state,
    required this.stale,
    required this.onOpen,
    required this.onHold,
    required this.onOpenQuestion,
    required this.onOpenAgent,
    this.indent = false,
    this.fresh = false,
    this.light,
    super.key,
  });

  final Workspace workspace;
  final WorkspaceFacts? facts;
  final AppState state;
  final bool stale;
  final VoidCallback onOpen;
  final VoidCallback onHold;
  final ValueChanged<String> onOpenQuestion;
  final ValueChanged<Pane> onOpenAgent;
  final bool indent;
  final bool fresh;

  /// The row voice last named (decision AS); the same light a new row takes.
  final VoiceLight? light;

  @override
  Widget build(BuildContext context) {
    final spoken = light;
    // A worker the lead started joining this workspace lights its row once
    // (decision BG, on AE's light); it is already on screen, so it keeps its place.
    final joined = joiningRow(state, workspace);
    // a worktree's row sits behind its project's hairline; its light still reaches the screen's edge
    final reach = indent ? AtSpace.edgeHome + 1 : 0.0;
    if (fresh) {
      return RowLight(key: ValueKey('fresh-${workspace.id}'), reachLeft: reach, builder: _row);
    }
    if (spoken != null && spoken.workspace == workspace.id) {
      return RowLight(key: ValueKey('voice-${spoken.stamp}-${workspace.id}'), reachLeft: reach, builder: _row);
    }
    if (joined != null) {
      return RowLight(
        key: ValueKey('join-${workspace.id}-${joined.millisecondsSinceEpoch}'),
        reachLeft: reach,
        reveal: false,
        builder: _row,
      );
    }
    return _row(0);
  }

  /// [light] runs 0 → 1 → 0 while a row lights up (decision AE).
  Widget _row(double light) {
    final facts = this.facts;
    final agents = agentsOf(workspace);
    final oldest = facts?.oldest;
    return HomeRow(
      row: HomeRowData(
        name: workspace.label,
        agents: agents.length,
        working: facts?.working ?? 0,
        questions: facts?.questions ?? 0,
        oldest: oldest == null
            ? null
            : (goal: oldest.goal.id, words: channelText(state, oldest.question.text)),
        silent: !(facts?.carriesGoals ?? true),
        busy: agents.any((pane) => pane.shown == AgentStatus.working),
        stale: stale,
      ),
      indent: indent,
      light: light,
      onOpen: onOpen,
      onHold: onHold,
      onAnswerOldest: () {
        if (oldest != null) {
          onOpenQuestion(oldest.question.task);
          return;
        }
        if (facts?.waiting.firstOrNull case final pane?) onOpenAgent(pane);
      },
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

  /// A smaller tile takes a smaller logo.
  final double size;
  final double glyph;

  /// The blocked corner, smaller with the tile.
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
          if (working) Positioned(top: 5, right: 5, child: StatusDot(color: AtColors.stWorking)),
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
            const SizedBox(height: 24),
            // The command is held to be copied, not to open Home's menu.
            HoldClaim(keepsHold: true, child: CodeTile('herdr --session $session workspace create --cwd <folder>')),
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
              'Start it on $host:',
              style: AtText.bodySoft,
            ),
            const SizedBox(height: 24),
            HoldClaim(keepsHold: true, child: CodeTile('herdr --session $session server')),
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
  late final _hold = AnimationController(vsync: this, duration: HoldName.hold, animationBehavior: AnimationBehavior.preserve);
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
          _SpaceHold: GestureRecognizerFactoryWithHandlers<_SpaceHold>(
            () => _SpaceHold(duration: HoldName.hold),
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

class _SpaceHold extends LongPressGestureRecognizer {
  _SpaceHold({super.duration});

  @override
  bool isPointerAllowed(PointerDownEvent event) =>
      !HoldClaim.kept(event.pointer) && super.isPointerAllowed(event);
}
