/// Home: one row per project, agent icons on the right, detail in the sheet.
library;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import '../state/derive.dart';
import '../state/settings.dart';

class HomeScreen extends StatelessWidget {
  const HomeScreen({
    required this.state,
    required this.settings,
    required this.onOpenAgent,
    required this.onOpenWorkspace,
    required this.onAgentMenu,
    required this.onSettings,
    required this.onRetry,
    required this.onPairAgain,
    super.key,
  });

  final AppState state;
  final Settings settings;
  final ValueChanged<Pane> onOpenAgent;

  /// Holds a workspace name: the workspace menu for that row.
  final ValueChanged<Workspace> onOpenWorkspace;

  /// Holds an agent icon: that agent's options.
  final ValueChanged<Pane> onAgentMenu;
  final VoidCallback onSettings;
  final VoidCallback onRetry;
  final VoidCallback onPairAgain;

  bool get _stale =>
      state.connection == Connection.offline || state.connection == Connection.reconnecting;

  @override
  Widget build(BuildContext context) {
    final showFoot = state.connection == Connection.offline;
    return ColoredBox(
      color: AtColors.bg,
      child: SafeArea(
        bottom: false,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _Rail(state: state, onSettings: onSettings),
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.only(top: 18, bottom: 24),
                child: _body(),
              ),
            ),
            if (showFoot)
              Container(
                decoration: const BoxDecoration(
                  border: Border(top: BorderSide(color: AtColors.line)),
                ),
                padding: const EdgeInsets.fromLTRB(AtSpace.edgeHome, 12, AtSpace.edgeHome, 20),
                child: Row(
                  children: [
                    Expanded(child: AtButton(label: 'Pair again', look: ButtonLook.ghost, onPressed: onPairAgain)),
                    const SizedBox(width: AtSpace.space2),
                    Expanded(child: AtButton(label: 'Retry now', look: ButtonLook.ghost, onPressed: onRetry)),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _body() {
    if (!state.hasFleet) {
      if (state.connection == Connection.live) return _Empty(session: state.session);
      return _Unreachable(host: state.host, session: state.session);
    }
    final projects = projectsOf(state);
    final numbers = agentNumbers(state);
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
          labels: settings.labelsOn,
          stale: _stale,
          last: i == projects.length - 1,
          onOpenAgent: onOpenAgent,
          onOpenWorkspace: onOpenWorkspace,
          onAgentMenu: onAgentMenu,
        ),
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children);
  }
}

class _Rail extends StatelessWidget {
  const _Rail({required this.state, required this.onSettings});

  final AppState state;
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
          Expanded(child: host),
          Text(
            '[ ${state.session} ]',
            style: AtText.label.copyWith(color: trouble ? AtColors.ink : AtColors.mu),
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
  });

  final Project project;
  final AppState state;
  final Map<String, String> numbers;
  final bool labels;
  final bool stale;
  final bool last;
  final ValueChanged<Pane> onOpenAgent;
  final ValueChanged<Workspace> onOpenWorkspace;
  final ValueChanged<Pane> onAgentMenu;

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
              workspace: main,
              state: state,
              numbers: numbers,
              labels: labels,
              stale: stale,
              onOpenAgent: onOpenAgent,
              onOpenWorkspace: onOpenWorkspace,
              onAgentMenu: onAgentMenu,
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
                      workspace: tree,
                      state: state,
                      numbers: numbers,
                      labels: labels,
                      stale: stale,
                      onOpenAgent: onOpenAgent,
                      onOpenWorkspace: onOpenWorkspace,
                      onAgentMenu: onAgentMenu,
                      indent: true,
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
    this.indent = false,
  });

  final Workspace workspace;
  final AppState state;
  final Map<String, String> numbers;
  final bool labels;
  final bool stale;
  final ValueChanged<Pane> onOpenAgent;
  final ValueChanged<Workspace> onOpenWorkspace;
  final ValueChanged<Pane> onAgentMenu;
  final bool indent;

  @override
  Widget build(BuildContext context) {
    final agents = agentsOf(workspace);
    final shells = shellCount(workspace);
    final quiet = agents.isEmpty ||
        agents.every((p) => p.agent!.status == AgentStatus.idle);
    final meta = [
      if (agents.isNotEmpty) '${agents.length} agent${agents.length == 1 ? '' : 's'}',
      if (shells > 0) '$shells shell${shells == 1 ? '' : 's'}',
    ].join(' · ');

    return SizedBox(
      height: indent ? 56 : AtSizes.rowMin,
      child: Padding(
        padding: EdgeInsets.fromLTRB(indent ? 12 : AtSpace.edgeHome, 8, AtSpace.edgeHome, 8),
        child: Row(
          children: [
            HoldName(
              label: '${workspace.label}, workspace menu',
              onOpen: () => onOpenWorkspace(workspace),
              child: SizedBox(
                width: indent ? 72 : 84,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      workspace.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AtText.ui.copyWith(
                        color: quiet || stale ? AtColors.mu : AtColors.ink,
                      ),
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
                  for (final pane in agents)
                    _AgentTileSlot(
                      pane: pane,
                      number: numbers[pane.id] ?? '01',
                      labels: labels,
                      stale: stale,
                      onTap: () => onOpenAgent(pane),
                      onHold: () => onAgentMenu(pane),
                    ),
                  if (shells > 0) _ShellTile(count: shells, labels: labels),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Up to three tiles sit right-aligned. More become one strip that scrolls
/// sideways, cut at three and a half tiles so the cut-off one says there is
/// more; needs-you sorts first, so it is never the hidden one.
class _Tiles extends StatelessWidget {
  const _Tiles({required this.children});

  final List<Widget> children;

  static const _gap = 6.0;
  static const _shown = 3;

  @override
  Widget build(BuildContext context) {
    if (children.length <= _shown) {
      return Wrap(alignment: WrapAlignment.end, spacing: _gap, runSpacing: _gap, children: children);
    }
    // the 50px tiles overhang the row's padding, as the wrapped ones do
    return OverflowBox(
      minWidth: 0,
      minHeight: 0,
      maxHeight: double.infinity,
      alignment: Alignment.centerRight,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: (_shown + 0.5) * AtSizes.tileSize + _shown * _gap),
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          physics: const ClampingScrollPhysics(),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              for (var i = 0; i < children.length; i++) ...[
                if (i > 0) const SizedBox(width: _gap),
                children[i],
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// A workspace name that opens its menu when held, one haptic tick on open.
///
/// Not [Pressable]: the design's hold is 450 ms, shorter than the platform's
/// long press, so the recognizer is given the duration outright. A tap does
/// nothing, and moving past the slop cancels, so scrolling never opens it.
class HoldName extends StatefulWidget {
  const HoldName({
    required this.label,
    required this.onOpen,
    required this.child,
    this.onTap,
    super.key,
  });

  /// The accessible name of the button, `<workspace>, workspace menu`.
  final String label;
  final VoidCallback onOpen;

  /// A plain tap, for targets that do something else when tapped (agent icons).
  final VoidCallback? onTap;
  final Widget child;

  static const hold = Duration(milliseconds: 450);

  @override
  State<HoldName> createState() => _HoldNameState();
}

class _HoldNameState extends State<HoldName> {
  bool _down = false;

  void _pressed(bool down) {
    if (_down != down) setState(() => _down = down);
  }

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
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
                recognizer.onLongPressDown = (_) => _pressed(true);
                recognizer.onLongPressCancel = () => _pressed(false);
                recognizer.onLongPressEnd = (_) => _pressed(false);
                recognizer.onLongPress = () {
                  _pressed(false);
                  HapticFeedback.lightImpact();
                  widget.onOpen();
                };
              },
            ),
          },
          child: AnimatedScale(
            scale: _down ? 0.97 : 1,
            duration: AtMotion.tPress,
            curve: AtMotion.easeOut,
            child: widget.child,
          ),
        ),
      );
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
      label: '$name, ${stale ? 'last seen ' : ''}${agent.status.word}'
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
    super.key,
  });

  final Pane pane;

  /// Without a live connection nothing may claim to be working, finished or waiting.
  final bool stale;
  final bool expanded;

  @override
  Widget build(BuildContext context) {
    final agent = pane.agent;
    final status = stale ? null : agent?.status;
    final blocked = status == AgentStatus.blocked;
    final working = status == AgentStatus.working;
    final done = status == AgentStatus.done && pane.seen == false;
    final ring = expanded
        ? (blocked ? 2.5 : 1.5)
        : (blocked ? 1.0 : (expanded ? 1.5 : 0.0));

    return SizedBox(
      width: AtSizes.tileSize,
      height: AtSizes.tileSize,
      child: Stack(
        children: [
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: blocked ? AtColors.need : AtColors.tile,
                border: blocked
                    ? Border.all(color: AtColors.needInk)
                    : (ring > 1 ? Border.all(color: AtColors.ink, width: ring) : null),
              ),
              child: Center(
                child: AgentLogo(
                  agent?.harness.name ?? 'shell',
                  size: AtSizes.glyphSize,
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
                size: const Size(12, 12),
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
