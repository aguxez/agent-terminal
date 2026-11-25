/// Home's hold ring (decision AA): at the finger while a press lasts toward
/// `--t-hold`, shown after 120 ms so a tap or the start of a scroll never
/// draws it, then filled linearly because time passes linearly.
library;

import 'package:material_ui/material_ui.dart';

import '../design/tokens.dart';

/// The ring's size; it is centred on the finger.
const holdRingSize = 44.0;

/// How long the press waits before the ring appears.
const holdRingWait = Duration(milliseconds: 120);

/// Draws the ring for [hold] (0 to 1 over `--t-hold`) and [fade] (the exit
/// once the hold fired). A [claimed] press shows nothing.
class HoldRingView extends StatelessWidget {
  const HoldRingView({required this.hold, required this.fade, this.claimed = false, super.key});

  final Animation<double> hold;
  final Animation<double> fade;
  final bool claimed;

  @override
  Widget build(BuildContext context) {
    final total = AtMotion.tHold.inMilliseconds;
    final wait = holdRingWait.inMilliseconds;
    final ms = hold.value * total;
    final shown = AtMotion.easeOut.transform(((ms - wait) / AtMotion.tPress.inMilliseconds).clamp(0.0, 1.0));
    final reduce = MediaQuery.disableAnimationsOf(context);
    final fill = fade.value > 0 ? 1.0 : (reduce ? 1.0 : ((ms - wait) / (total - wait)).clamp(0.0, 1.0));
    final opacity = claimed ? 0.0 : shown * (1 - fade.value);
    if (opacity <= 0) return const SizedBox(width: holdRingSize, height: holdRingSize);
    return Opacity(
      opacity: opacity,
      child: Transform.scale(
        scale: reduce || fade.value > 0 ? 1 : 0.9 + 0.1 * shown,
        child: CustomPaint(size: const Size(holdRingSize, holdRingSize), painter: _RingPainter(fill)),
      ),
    );
  }
}

class _RingPainter extends CustomPainter {
  _RingPainter(this.fill);

  final double fill;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromCircle(center: size.center(Offset.zero), radius: 19);
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    canvas.drawOval(rect, stroke..color = AtColors.line);
    if (fill > 0) canvas.drawArc(rect, -1.5707963, 6.2831853 * fill, false, stroke..color = AtColors.ink);
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.fill != fill;
}
