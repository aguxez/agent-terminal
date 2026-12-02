/// Motion the design's screens carry but `tokens.css` does not.
library;

import 'package:flutter/widgets.dart';

/// How long Hold to terminate is held before it fires (decision CJ); the fill
/// runs linearly over it, so it reads as a timer.
const tTerminate = Duration(milliseconds: 1000);

/// The same hold where the system asks for less motion: nothing fills, so the
/// finger waits less.
const tTerminateStill = Duration(milliseconds: 600);

/// Decision AE's light, in full: `sheet.html` runs `row-glow` for 1800 ms after
/// a 160 ms wait, the selected-row surface rising, holding and settling. A row
/// a worker joins (decision BG) takes the same run.
const aeLight = Duration(milliseconds: 1960);

/// AE's light over [aeLight]: it waits for the sheet to go, rises, holds, then
/// settles (ms: 160, 288, 432, 1080).
final aeLightCurve = TweenSequence<double>([
  TweenSequenceItem(tween: ConstantTween(0), weight: 160),
  TweenSequenceItem(tween: Tween<double>(begin: 0, end: 1).chain(CurveTween(curve: Curves.ease)), weight: 288),
  TweenSequenceItem(tween: ConstantTween(1), weight: 432),
  TweenSequenceItem(tween: Tween<double>(begin: 1, end: 0).chain(CurveTween(curve: Curves.ease)), weight: 1080),
]);

/// Plays decision AE's light once: [builder] draws it at 0 before it rises, 1
/// while it holds and 0 again once it has settled. Colour only, so nothing
/// moves, and reduced motion keeps it because there is nothing to turn off.
class LightOnce extends StatefulWidget {
  const LightOnce({required this.builder, this.reveal = false, super.key});

  /// Builds what the light falls on, from 0 (as it looks without one) to 1.
  final Widget Function(double light) builder;

  /// Puts what it lights into view at once as it lights: a row the phone just
  /// made may sit below the fold. A worker joining is already on screen and
  /// keeps its place (decision BG).
  final bool reveal;

  @override
  State<LightOnce> createState() => _LightOnceState();
}

class _LightOnceState extends State<LightOnce> with SingleTickerProviderStateMixin {
  // Reduced motion would otherwise run the light at a twentieth of its length.
  late final _light = AnimationController(vsync: this, duration: aeLight, animationBehavior: AnimationBehavior.preserve)
    ..forward();
  late final _value = aeLightCurve.animate(_light);

  @override
  void initState() {
    super.initState();
    if (!widget.reveal) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      Scrollable.ensureVisible(context, alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd);
    });
  }

  @override
  void dispose() {
    _light.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: _value,
        builder: (context, _) => widget.builder(_value.value),
      );
}
