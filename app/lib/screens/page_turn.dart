/// A page's entrance, Next's in the terminal (decision AI) and a thread's or
/// the channel's in decision BS: it fades in while it comes from [from] px
/// to the side, in `--t-flip` on `--ease-out`.
library;

import 'package:flutter/widgets.dart';

import '../design/tokens.dart';

/// Plays on mount when [playOnMount] is set, and again each time [turn]
/// changes; a positive [from] comes in from the right, a negative from the
/// left. Reduced motion lands it at once.
class PageTurn extends StatefulWidget {
  const PageTurn({
    required this.child,
    this.turn = 0,
    this.from = 16,
    this.playOnMount = true,
    super.key,
  });

  final Widget child;
  final int turn;
  final double from;
  final bool playOnMount;

  @override
  State<PageTurn> createState() => _PageTurnState();
}

class _PageTurnState extends State<PageTurn> with SingleTickerProviderStateMixin {
  late final AnimationController _run = AnimationController(vsync: this, duration: AtMotion.tFlip);
  late final CurvedAnimation _curve = CurvedAnimation(parent: _run, curve: AtMotion.easeOut);
  double _from = 0;

  /// The first play waits for dependencies: reduced motion comes from
  /// MediaQuery, which initState may not read.
  bool _started = false;

  @override
  void initState() {
    super.initState();
    _run.value = 1;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    if (widget.playOnMount) _play();
  }

  @override
  void didUpdateWidget(PageTurn old) {
    super.didUpdateWidget(old);
    if (old.turn != widget.turn) _play();
  }

  void _play() {
    _from = widget.from;
    if (MediaQuery.disableAnimationsOf(context)) return;
    _run.forward(from: 0);
  }

  @override
  void dispose() {
    _curve.dispose();
    _run.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _curve,
    builder: (context, child) {
      // The wrappers stay at rest, or the page would remount when it lands.
      final t = _curve.value;
      return Opacity(
        opacity: t,
        child: Transform.translate(offset: Offset(_from * (1 - t), 0), child: child),
      );
    },
    child: RepaintBoundary(child: widget.child),
  );
}

/// BB's sideways rule, shared by the terminal's two-finger swipe and the
/// thread's edge swipe: letting go past this share of the width goes, a tick
/// says so, and a flick faster than [sideFlick] px/s goes at any distance.
const sideArmAt = 0.4;
const sideFlick = 500.0;

/// Where a view let go early returns: critically damped, which a finger can catch.
final sideSpring = SpringDescription.withDampingRatio(mass: 1, stiffness: 500, ratio: 1);

/// How much of a view is left while a finger has carried it [share] of its width.
double sideFade(double share) => (1 - share.abs()).clamp(0.0, 1.0);
