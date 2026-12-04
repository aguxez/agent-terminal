/// The ring under a finger resting on open canvas (Open Design
/// `explorations/beyond-chat/canvas.html`, `pressAt()`).
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../../design/tokens.dart';
import 'canvas_gesture.dart' show canvasVoice;

const holdRingSize = 72.0;

/// Fills toward the moment the canvas listens, so which of the two a rest will
/// be is seen coming. Under reduced motion it stands full.
class HoldRing extends StatefulWidget {
  const HoldRing({required this.at, super.key});

  /// Where the finger rests; null while none does.
  final ValueListenable<Offset?> at;

  @override
  State<HoldRing> createState() => _HoldRingState();
}

class _HoldRingState extends State<HoldRing> with TickerProviderStateMixin {
  late final _in = AnimationController(vsync: this, duration: AtMotion.tFade);
  late final _full = AnimationController(vsync: this, duration: canvasVoice - AtMotion.tHold);
  late final _shown = CurvedAnimation(parent: _in, curve: AtMotion.easeOut, reverseCurve: AtMotion.reverseEaseOut);
  Offset _at = Offset.zero;

  @override
  void initState() {
    super.initState();
    widget.at.addListener(_rested);
  }

  void _rested() {
    final at = widget.at.value;
    if (at == null) {
      _full.stop();
      _in.reverse();
      return;
    }
    setState(() => _at = at);
    if (MediaQuery.disableAnimationsOf(context)) {
      _full.value = 1;
    } else {
      _full.forward(from: 0);
    }
    _in.forward();
  }

  @override
  void dispose() {
    widget.at.removeListener(_rested);
    _shown.dispose();
    _in.dispose();
    _full.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    Widget ring = DecoratedBox(
      decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: AtColors.ink)),
      child: ScaleTransition(
        scale: _full.drive(Tween(begin: 0.2, end: 1)),
        child: DecoratedBox(
          decoration: BoxDecoration(shape: BoxShape.circle, color: AtColors.ink.withValues(alpha: 0.1)),
        ),
      ),
    );
    if (!still) ring = ScaleTransition(scale: _shown.drive(Tween(begin: 0.8, end: 1)), child: ring);
    return Stack(
      children: [
        Positioned(
          left: _at.dx - holdRingSize / 2,
          top: _at.dy - holdRingSize / 2,
          width: holdRingSize,
          height: holdRingSize,
          child: FadeTransition(opacity: _shown, child: ring),
        ),
      ],
    );
  }
}
