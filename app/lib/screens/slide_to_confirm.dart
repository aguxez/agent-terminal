import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';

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

  static const _settle = AtMotion.tClose;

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
                child: _knob(muted),
                builder: (context, knob) {
                  final x = _x.value * _travel;
                  final fill = width <= 0 ? 0.0 : (x + SlideToConfirm.knob + SlideToConfirm.inset) / width;
                  final fade = widget.committed ? 1.0 : math.max(0.0, 1 - _x.value * 1.6);
                  return Stack(
                    children: [
                      Positioned.fill(
                        child: Transform(
                          alignment: Alignment.centerLeft,
                          transform: Matrix4.diagonal3Values(muted ? 0 : fill, 1, 1),
                          child: ColoredBox(color: AtColors.ink),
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
                        child: Transform.translate(offset: Offset(x, 0), child: knob),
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
