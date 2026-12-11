/// The group model's agent tile and the strip's cell (decisions CH, CM). A
/// state change plays once, only here; a lasting state never moves.
library;

import 'dart:async';

import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../design/focus_ring.dart';
import 'hold_to_confirm.dart';

/// What a tile draws.
final class TileAgent {
  const TileAgent({required this.id, required this.name, required this.harness, required this.status, this.leads});

  /// Stable across repaints, so a tile knows its own state changed.
  final String id;
  final String name;

  /// The harness whose logo it carries.
  final String harness;

  /// Null when it is not known now (devbox away): no mark, no yellow.
  final AgentStatus? status;

  /// The number of the goal it leads, without `#`.
  final String? leads;

  bool get needsYou => status == AgentStatus.blocked;

  /// `codex-2, needs you`, `hermes-7, working, leads goal 23`.
  String get said => [name, status?.word ?? 'last seen', if (leads case final leads?) 'leads goal $leads'].join(', ');
}

/// The tile as it stands. [fill] is how far the yellow has come from the left
/// edge, [edge] how far its ink edge and corner have landed, [mark] how far
/// the state's own mark is in.
class AgentSquare extends StatelessWidget {
  AgentSquare(this.agent, {this.size = AtSizes.tileSize, double? fill, double? edge, this.mark = 1, super.key})
      : fill = fill ?? (agent.needsYou ? 1 : 0),
        edge = edge ?? (agent.needsYou ? 1 : 0);

  final TileAgent agent;
  final double size;
  final double fill;
  final double edge;
  final double mark;

  @override
  Widget build(BuildContext context) {
    final dot = switch (agent.status) {
      AgentStatus.working => AtColors.stWorking,
      AgentStatus.done => AtColors.stDone,
      _ => null,
    };
    return SizedBox.square(
      dimension: size,
      child: Stack(
        fit: StackFit.expand,
        children: [
          ColoredBox(color: AtColors.tile),
          if (fill > 0)
            FractionallySizedBox(
              key: const ValueKey('need fill'),
              alignment: Alignment.centerLeft,
              widthFactor: fill,
              child: ColoredBox(color: AtColors.need),
            ),
          Center(
            child: AgentLogo(agent.harness, size: AtSizes.glyphSize, color: Color.lerp(AtColors.ink, AtColors.needInk, fill)),
          ),
          if (edge > 0)
            Opacity(
              key: const ValueKey('need edge'),
              opacity: edge,
              child: DecoratedBox(
                decoration: BoxDecoration(border: Border.all(color: AtColors.needInk)),
                child: Align(
                  alignment: Alignment.topRight,
                  child: CustomPaint(size: const Size.square(10), painter: _NeedCorner(AtColors.needInk)),
                ),
              ),
            ),
          if (dot != null)
            Positioned(
              right: 5,
              bottom: 5,
              width: AtSizes.mark,
              height: AtSizes.mark,
              child: Opacity(
                key: const ValueKey('state mark'),
                opacity: mark,
                child: DecoratedBox(decoration: BoxDecoration(color: dot, shape: BoxShape.circle)),
              ),
            ),
          if (agent.leads != null && !agent.needsYou)
            Positioned(
              key: const ValueKey('lead bar'),
              left: 0,
              right: 0,
              bottom: 0,
              height: 2,
              child: ColoredBox(color: AtColors.ink),
            ),
        ],
      ),
    );
  }
}

class _NeedCorner extends CustomPainter {
  _NeedCorner(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) => canvas.drawPath(
        Path()
          ..moveTo(0, 0)
          ..lineTo(size.width, 0)
          ..lineTo(size.width, size.height)
          ..close(),
        Paint()..color = color,
      );

  @override
  bool shouldRepaint(_NeedCorner old) => old.color != color;
}

/// How far a tile's own terminate has come (decision CR).
enum TileEnd { none, held, sent }

/// One agent in a workspace's strip. Starting to need you, it fills with
/// yellow from its left edge over `--t-state-in`, its edge and corner landing
/// after; answered, it drains over `--t-state-out`. A tile first drawn is
/// still, and reduced motion flips at once.
class StripTile extends StatefulWidget {
  const StripTile({required this.agent, required this.onTap, this.end = TileEnd.none, this.onTerminate, super.key});

  final TileAgent agent;
  final VoidCallback onTap;
  final TileEnd end;

  /// Asked twice, by a screen reader or by Delete; null where the agent has
  /// no terminate.
  final VoidCallback? onTerminate;

  @override
  State<StripTile> createState() => _StripTileState();
}

class _StripTileState extends State<StripTile> with SingleTickerProviderStateMixin {
  late final _change = AnimationController(vsync: this, value: 1);
  bool _armed = false;

  /// How far the yellow had come when the change began.
  late double _from = widget.agent.needsYou ? 1 : 0;

  Duration get _travel => widget.agent.needsYou ? AtMotion.tStateIn : AtMotion.tStateOut;

  ({double fill, double edge, double mark}) get _now {
    final needs = widget.agent.needsYou;
    if (_change.isCompleted) return (fill: needs ? 1 : 0, edge: needs ? 1 : 0, mark: 1);
    final at = _change.value * (_travel + AtMotion.tFade).inMicroseconds;
    final moved = AtMotion.easeInOut.transform((at / _travel.inMicroseconds).clamp(0.0, 1.0));
    final landed = AtMotion.easeOut.transform(((at - _travel.inMicroseconds) / AtMotion.tFade.inMicroseconds).clamp(0.0, 1.0));
    return needs
        ? (fill: _from + (1 - _from) * moved, edge: landed, mark: 1)
        : (fill: _from * (1 - moved), edge: 0, mark: landed);
  }

  @override
  void didUpdateWidget(StripTile old) {
    super.didUpdateWidget(old);
    final was = old.agent;
    final now = widget.agent;
    final another = was.id != now.id || was.status == null || now.status == null;
    if (another) {
      _change.value = 1;
      return;
    }
    if (was.needsYou == now.needsYou) return;
    // Measured against the state it is leaving, so a change caught mid-way
    // carries on from the yellow already there.
    final from = _change.isCompleted ? (was.needsYou ? 1.0 : 0.0) : _fillOf(was);
    if (MediaQuery.disableAnimationsOf(context)) {
      _change.value = 1;
      return;
    }
    _from = from;
    _change.duration = _travel + AtMotion.tFade;
    unawaited(_change.forward(from: 0));
  }

  double _fillOf(TileAgent was) {
    final travel = was.needsYou ? AtMotion.tStateIn : AtMotion.tStateOut;
    final at = _change.value * (travel + AtMotion.tFade).inMicroseconds;
    final moved = AtMotion.easeInOut.transform((at / travel.inMicroseconds).clamp(0.0, 1.0));
    return was.needsYou ? _from + (1 - _from) * moved : _from * (1 - moved);
  }

  void _press() {
    final terminate = widget.onTerminate;
    if (terminate == null) return;
    if (!_armed) {
      setState(() => _armed = true);
      return;
    }
    setState(() => _armed = false);
    terminate();
  }

  Widget _marked(Widget square) => switch (widget.end) {
        TileEnd.none => square,
        TileEnd.held => DecoratedBox(
            key: const ValueKey('terminate held'),
            position: DecorationPosition.foreground,
            decoration: BoxDecoration(border: Border.all(color: AtColors.stFailed, width: 1.5)),
            child: square,
          ),
        TileEnd.sent => Opacity(
            key: const ValueKey('terminate sent'),
            opacity: 0.6,
            child: DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: BoxDecoration(color: AtColors.stFailed),
              child: square,
            ),
          ),
      };

  @override
  void dispose() {
    _change.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final terminable = widget.onTerminate != null;
    final armed = _armed && terminable;
    return Semantics(
      container: true,
      button: true,
      label: widget.agent.said,
      hint: armed ? HoldToConfirm.terminateArmedLabel : null,
      onTap: widget.onTap,
      customSemanticsActions: terminable
          ? {CustomSemanticsAction(label: armed ? HoldToConfirm.terminateArmedLabel : 'Terminate'): _press}
          : null,
      excludeSemantics: true,
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onFocusChange: (focused) {
          if (!focused && _armed) setState(() => _armed = false);
        },
        child: FocusRing(
          onActivate: widget.onTap,
          onKey: terminable ? {LogicalKeyboardKey.delete: _press} : null,
          child: Pressable(
            onTap: widget.onTap,
            child: _marked(
              AnimatedBuilder(
                animation: _change,
                builder: (_, _) {
                  final now = _now;
                  return AgentSquare(widget.agent, size: AtSizes.hit, fill: now.fill, edge: now.edge, mark: now.mark);
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}
