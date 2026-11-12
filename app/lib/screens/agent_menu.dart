/// The agent menu: options for one agent, opened by holding its icon on Home.
/// Terminate is the only one for now (Open Design decision W).
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import 'menu_parts.dart';

class AgentMenu extends StatefulWidget {
  const AgentMenu({
    required this.state,
    required this.pane,
    required this.name,
    required this.path,
    required this.onTerminate,
    super.key,
  });

  final AppState state;

  /// The pane as the menu opened on it: once terminated it leaves the fleet,
  /// and the menu still has to say which agent went.
  final Pane pane;

  /// `hermes 01`.
  final String name;

  /// `screens › tab 1 › hermes 01`.
  final String path;
  final VoidCallback onTerminate;

  /// How long `✓ hermes 01 terminated` stays before the menu closes.
  static const doneHold = Duration(milliseconds: 900);

  @override
  State<AgentMenu> createState() => _AgentMenuState();
}

class _AgentMenuState extends State<AgentMenu> {
  bool _confirm = false;
  Timer? _closing;

  Termination? get _termination {
    final termination = widget.state.termination;
    return termination?.pane == widget.pane.id ? termination : null;
  }

  @override
  void didUpdateWidget(AgentMenu old) {
    super.didUpdateWidget(old);
    if (_termination is TerminateDone && _closing == null) {
      _closing = Timer(AgentMenu.doneHold, () {
        if (mounted) Navigator.of(context).maybePop();
      });
    }
  }

  @override
  void dispose() {
    _closing?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final busy = _termination is TerminateSent;
    return PopScope(
      // Back on the confirm returns to the options; nothing leaves while herdr works.
      canPop: !busy && (!_confirm || _termination is TerminateDone),
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !busy && _confirm) setState(() => _confirm = false);
      },
      child: SheetSurface(
        padding: const EdgeInsets.fromLTRB(AtSpace.edgeSheet, 6, AtSpace.edgeSheet, AtSpace.space5),
        child: BlurIn(key: ValueKey(_confirm), child: _confirm ? _confirmLevel() : _menu()),
      ),
    );
  }

  bool get _stale => widget.state.connection != Connection.live;

  Widget _menu() {
    final kind = widget.pane.agent?.harness.name ?? 'agent';
    final host = widget.state.host;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Row(
            children: [
              AgentLogo(kind, size: 26),
              const SizedBox(width: 10),
              Expanded(child: Lbl(widget.path)),
            ],
          ),
        ),
        MenuRows(
          children: [
            MenuRow(
              name: 'Terminate',
              detail: 'stops $kind and closes its pane',
              action: '›',
              semanticsLabel: 'Terminate ${widget.name}',
              onTap: _stale ? null : () => setState(() => _confirm = true),
            ),
          ],
        ),
        if (widget.state.connection == Connection.offline)
          MenuNote('// $host is offline, so nothing can be terminated'),
        if (widget.state.connection == Connection.reconnecting ||
            widget.state.connection == Connection.connecting)
          MenuNote('// reconnecting to $host', ring: true),
      ],
    );
  }

  Widget _confirmLevel() {
    final termination = _termination;
    final busy = termination is TerminateSent;
    final working = widget.pane.agent?.status == AgentStatus.working;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Transform.translate(
          // the back control's hit area hangs into the edge, its glyph lines up with the text
          offset: const Offset(-12, 0),
          child: Row(
            children: [
              Semantics(
                button: true,
                label: 'Back to options',
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: busy || termination is TerminateDone ? null : () => setState(() => _confirm = false),
                  child: SizedBox(
                    width: AtSizes.hit,
                    height: AtSizes.hit,
                    child: Center(
                      child: Glyph(GlyphShape.back, size: 18, color: busy ? AtColors.mu : AtColors.ink),
                    ),
                  ),
                ),
              ),
              Expanded(child: Lbl(widget.path, maxLines: 1)),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Text('Terminate ${widget.name}?', style: AtText.display),
        const SizedBox(height: 6),
        Text(
          "// ${working ? 'it stops mid-task and ' : ''}its pane closes on ${widget.state.host}. this can't be undone.",
          style: AtText.label,
        ),
        const SizedBox(height: AtSpace.space5),
        if (termination is TerminateDone)
          BlurIn(child: _Done(name: termination.name))
        else
          SlideToConfirm(
            label: 'slide to terminate',
            busyLabel: 'terminating …',
            semanticsLabel: 'Terminate ${widget.name}',
            committed: busy,
            enabled: !_stale,
            onCommit: widget.onTerminate,
          ),
        if (termination is TerminateRefused) ...[
          MenuNote("// ${termination.name} wasn't terminated", alert: true),
          const SizedBox(height: AtSpace.space2),
          CodeTile(termination.reason),
        ] else if (_stale && !busy)
          MenuNote('// reconnecting to ${widget.state.host}', ring: true),
      ],
    );
  }
}

class _Done extends StatelessWidget {
  const _Done({required this.name});

  final String name;

  @override
  Widget build(BuildContext context) => Semantics(
        liveRegion: true,
        child: SizedBox(
          height: 56,
          child: Row(
            children: [
              Text('✓', style: AtText.mono.copyWith(fontSize: 15, color: AtColors.ink)),
              const SizedBox(width: 8),
              Text('$name terminated', style: AtText.ui),
            ],
          ),
        ),
      );
}

/// A track the knob must cross, left to right, to confirm something that
/// can't be undone. Letting go before [commitAt] springs back; a plain tap
/// nudges the knob to show the way. Screen readers and keyboards confirm by
/// activating the knob, which carries the action's name.
class SlideToConfirm extends StatefulWidget {
  const SlideToConfirm({
    required this.label,
    required this.busyLabel,
    required this.semanticsLabel,
    required this.onCommit,
    this.committed = false,
    this.enabled = true,
    super.key,
  });

  final String label;
  final String busyLabel;
  final String semanticsLabel;
  final VoidCallback onCommit;

  /// Held at the end while the action runs; false again springs it back.
  final bool committed;
  final bool enabled;

  static const commitAt = 0.85;
  static const height = 56.0;
  static const knob = 48.0;
  static const inset = 4.0;

  @override
  State<SlideToConfirm> createState() => _SlideToConfirmState();
}

class _SlideToConfirmState extends State<SlideToConfirm> with SingleTickerProviderStateMixin {
  /// Knob travel, 0 at rest to 1 at the far end.
  late final AnimationController _x = AnimationController(vsync: this, value: widget.committed ? 1 : 0);
  double _travel = 0;
  bool _dragging = false;
  bool _armed = false;

  static const _settle = Duration(milliseconds: 220);

  bool get _live => widget.enabled && !widget.committed;

  @override
  void didUpdateWidget(SlideToConfirm old) {
    super.didUpdateWidget(old);
    if (old.committed != widget.committed) _to(widget.committed ? 1 : 0);
  }

  @override
  void dispose() {
    _x.dispose();
    super.dispose();
  }

  void _to(double target) {
    if (MediaQuery.disableAnimationsOf(context)) {
      _x.value = target;
    } else {
      _x.animateTo(target, duration: _settle, curve: AtMotion.easeOut);
    }
  }

  void _commit() {
    if (!_live) return;
    HapticFeedback.mediumImpact();
    _to(1);
    widget.onCommit();
  }

  void _start(DragStartDetails _) {
    if (!_live) return;
    _x.stop();
    _dragging = true;
    _armed = false;
  }

  void _update(DragUpdateDetails details) {
    if (!_dragging || _travel <= 0) return;
    _x.value = (_x.value + details.delta.dx / _travel).clamp(0.0, 1.0);
    // one tick where letting go starts to count, so the finger knows before it lifts
    final armed = _x.value >= SlideToConfirm.commitAt;
    if (armed && !_armed) HapticFeedback.selectionClick();
    _armed = armed;
  }

  void _end() {
    if (!_dragging) return;
    _dragging = false;
    if (_x.value >= SlideToConfirm.commitAt) {
      _commit();
    } else {
      _to(0);
    }
  }

  void _nudge() {
    if (!_live || _dragging || _travel <= 0 || MediaQuery.disableAnimationsOf(context)) return;
    _x
        .animateTo(16 / _travel, duration: const Duration(milliseconds: 130), curve: AtMotion.easeOut)
        .whenCompleteOrCancel(() {
      if (mounted && !_dragging && !widget.committed) {
        _x.animateTo(0, duration: const Duration(milliseconds: 190), curve: AtMotion.easeOut);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final muted = !widget.enabled && !widget.committed;
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        _travel = math.max(0, width - SlideToConfirm.knob - 2 * SlideToConfirm.inset);
        return SizedBox(
          height: SlideToConfirm.height,
          child: DecoratedBox(
            decoration: BoxDecoration(color: AtColors.tile, border: Border.all(color: AtColors.line)),
            child: ClipRect(
              child: AnimatedBuilder(
                animation: _x,
                builder: (context, _) {
                  final x = _x.value * _travel;
                  final fill = width <= 0 ? 0.0 : (x + SlideToConfirm.knob + SlideToConfirm.inset) / width;
                  final fade = widget.committed ? 1.0 : math.max(0.0, 1 - _x.value * 1.6);
                  return Stack(
                    children: [
                      Positioned.fill(
                        child: Transform(
                          alignment: Alignment.centerLeft,
                          transform: Matrix4.diagonal3Values(muted ? 0 : fill, 1, 1),
                          child: const ColoredBox(color: AtColors.ink),
                        ),
                      ),
                      Positioned.fill(
                        left: 64,
                        right: 16,
                        child: Center(
                          child: ExcludeSemantics(
                            child: Text(
                              widget.committed ? widget.busyLabel : widget.label,
                              maxLines: 1,
                              overflow: TextOverflow.fade,
                              softWrap: false,
                              style: AtText.mono.copyWith(
                                fontSize: 13,
                                color: (widget.committed ? AtColors.paper : (muted ? AtColors.mu : AtColors.ink))
                                    .withValues(alpha: fade),
                              ),
                            ),
                          ),
                        ),
                      ),
                      Positioned(
                        left: SlideToConfirm.inset,
                        top: SlideToConfirm.inset,
                        child: Transform.translate(offset: Offset(x, 0), child: _knob(muted)),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _knob(bool muted) => FocusableActionDetector(
        enabled: _live,
        actions: <Type, Action<Intent>>{
          ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) {
            _commit();
            return null;
          }),
        },
        child: Semantics(
          button: true,
          enabled: _live,
          label: widget.semanticsLabel,
          onTap: _live ? _commit : null,
          excludeSemantics: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onHorizontalDragStart: _start,
            onHorizontalDragUpdate: _update,
            onHorizontalDragEnd: (_) => _end(),
            onHorizontalDragCancel: _end,
            onTap: _nudge,
            child: SizedBox.square(
              dimension: SlideToConfirm.knob,
              child: ColoredBox(
                color: muted ? AtColors.line : AtColors.ink,
                child: Center(
                  child: Text(
                    '→',
                    style: AtText.mono.copyWith(fontSize: 18, color: muted ? AtColors.mu : AtColors.paper, height: 1),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
}
