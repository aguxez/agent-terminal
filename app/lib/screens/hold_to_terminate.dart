/// Hold to terminate (decision CJ): an outlined row whose failed-red fill
/// grows left to right while held, so it reads as a timer, and draws back on
/// release. A keyboard or a screen reader presses it twice.
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../design/motion.dart';
import '../design/style.dart';
import '../design/tokens.dart';
import '../design/focus_ring.dart';

class HoldToTerminate extends StatefulWidget {
  const HoldToTerminate({required this.onTerminate, super.key});

  /// Null while it cannot be sent.
  final VoidCallback? onTerminate;

  static const label = 'Hold to terminate';
  static const armedLabel = 'Press again to terminate';

  @override
  State<HoldToTerminate> createState() => _HoldToTerminateState();
}

class _HoldToTerminateState extends State<HoldToTerminate> with SingleTickerProviderStateMixin {
  late final _fill = AnimationController(vsync: this);
  Timer? _held;
  int? _pointer;
  bool _armed = false;

  @override
  void dispose() {
    _held?.cancel();
    _fill.dispose();
    super.dispose();
  }

  void _down(PointerDownEvent event) {
    if (widget.onTerminate == null || _pointer != null) return;
    _pointer = event.pointer;
    final still = MediaQuery.disableAnimationsOf(context);
    if (still) {
      _fill.value = 1;
    } else {
      unawaited(_fill.animateTo(1, duration: tTerminate));
    }
    _held = Timer(still ? tTerminateStill : tTerminate, _commit);
  }

  void _commit() {
    final terminate = widget.onTerminate;
    if (terminate == null) return;
    unawaited(HapticFeedback.mediumImpact());
    terminate();
  }

  void _move(PointerMoveEvent event) {
    final box = context.findRenderObject();
    if (event.pointer != _pointer || box is! RenderBox) return;
    if (!box.size.contains(event.localPosition)) _release(event.pointer);
  }

  void _release(int pointer) {
    if (pointer != _pointer) return;
    _pointer = null;
    _held?.cancel();
    _held = null;
    if (MediaQuery.disableAnimationsOf(context)) {
      _fill.value = 0;
    } else {
      unawaited(_fill.animateBack(0, duration: AtMotion.tClose, curve: AtMotion.easeOut));
    }
  }

  void _press() {
    if (widget.onTerminate == null) return;
    if (_armed) {
      setState(() => _armed = false);
      _commit();
    } else {
      setState(() => _armed = true);
    }
  }

  Widget _face(String text, Color color) => Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: AtSpace.space4, vertical: AtSpace.space3),
          child: Text(text, textAlign: TextAlign.center, style: AtText.ui.copyWith(color: color)),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final live = widget.onTerminate != null;
    final text = _armed ? HoldToTerminate.armedLabel : HoldToTerminate.label;
    return Semantics(
      container: true,
      button: true,
      enabled: live,
      label: text,
      onTap: live ? _press : null,
      excludeSemantics: true,
      child: FocusRing(
        onActivate: live ? _press : null,
        child: Listener(
          onPointerDown: _down,
          onPointerMove: _move,
          onPointerUp: (event) => _release(event.pointer),
          onPointerCancel: (event) => _release(event.pointer),
          // A held finger that drifts is still holding, not scrolling the sheet.
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true,
            onVerticalDragStart: live ? (_) {} : null,
            child: Container(
              constraints: const BoxConstraints(minHeight: AtSizes.btnH),
              foregroundDecoration: BoxDecoration(border: Border.all(color: AtColors.line)),
              child: Stack(
                fit: StackFit.passthrough,
                children: [
                  ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: AtSizes.btnH),
                    child: _face(text, live ? AtColors.stFailed : AtColors.mu),
                  ),
                  Positioned.fill(
                    child: AnimatedBuilder(
                      animation: _fill,
                      builder: (_, child) => ClipRect(
                        key: const ValueKey('terminate fill'),
                        clipper: _FromLeft(_fill.value),
                        child: child,
                      ),
                      child: ColoredBox(color: AtColors.stFailed, child: _face(text, AtColors.paper)),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FromLeft extends CustomClipper<Rect> {
  const _FromLeft(this.share);

  final double share;

  @override
  Rect getClip(Size size) => Rect.fromLTWH(0, 0, size.width * share, size.height);

  @override
  bool shouldReclip(_FromLeft old) => old.share != share;
}
