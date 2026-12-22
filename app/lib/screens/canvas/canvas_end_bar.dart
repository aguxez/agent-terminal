/// Terminating an agent from its canvas tile (decision CR): the finger covers
/// the tile, so the timer is a ring around the finger, with a label above that
/// names the agent and says what came of it.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../../design/glass.dart';
import '../../design/motion.dart';
import '../../design/style.dart';
import '../../design/tokens.dart';

/// How long the bar stays once the terminate has gone, and on a refusal.
const endActingFor = Duration(milliseconds: 900);
const endRefusedFor = Duration(seconds: 4);

const endRingSize = 136.0;

/// What the bar says, over the point [at] on the canvas.
sealed class EndNotice {
  const EndNotice(this.at);

  final Offset at;
  String get said;
}

final class EndHolding extends EndNotice {
  const EndHolding(this.name, super.at);

  final String name;

  @override
  String get said => 'Hold to terminate $name';
}

final class EndActing extends EndNotice {
  const EndActing(this.name, super.at);

  final String name;

  @override
  String get said => 'Terminating $name';
}

final class EndRefusal extends EndNotice {
  const EndRefusal(this.reason, super.at);

  final String reason;

  @override
  String get said => 'Not terminated · $reason';
}

class EndBar extends StatefulWidget {
  const EndBar({required this.notice, super.key});

  /// Null while there is nothing to say.
  final ValueListenable<EndNotice?> notice;

  @override
  State<EndBar> createState() => _EndBarState();
}

class _EndBarState extends State<EndBar> with TickerProviderStateMixin {
  late final _in = AnimationController(vsync: this, duration: AtMotion.tClose);
  late final _fill = AnimationController(vsync: this, duration: tTerminate);
  late final _ring = AnimationController(vsync: this, duration: AtMotion.tClose);

  /// Kept while the bar fades out.
  EndNotice? _last;

  @override
  void initState() {
    super.initState();
    widget.notice.addListener(_changed);
  }

  /// To [to] over the close, or at once where less motion is asked for.
  void _move(AnimationController controller, double to, {required bool still}) {
    if (still) {
      controller.value = to;
    } else {
      unawaited(controller.animateTo(to, duration: AtMotion.tClose, curve: AtMotion.easeOut));
    }
  }

  void _changed() {
    final notice = widget.notice.value;
    final still = MediaQuery.disableAnimationsOf(context);
    if (notice == null) {
      if (_last is EndHolding) _move(_fill, 0, still: still);
      _move(_ring, 0, still: still);
      _move(_in, 0, still: still);
      return;
    }
    setState(() => _last = notice);
    switch (notice) {
      case EndHolding():
        if (still) {
          _fill.value = 1;
        } else {
          unawaited(_fill.forward(from: 0));
        }
        _move(_ring, 1, still: still);
      case EndActing():
        _fill.value = 1;
        _move(_ring, 0, still: still);
      case EndRefusal():
        _ring.value = 0;
    }
    _move(_in, 1, still: still);
  }

  @override
  void dispose() {
    widget.notice.removeListener(_changed);
    _in.dispose();
    _ring.dispose();
    _fill.dispose();
    super.dispose();
  }

  Widget _label(EndNotice notice) => Container(
        key: const ValueKey('end bar'),
        constraints: const BoxConstraints(minWidth: 220, minHeight: AtSizes.btnH),
        decoration: BoxDecoration(
          color: notice is EndActing ? AtColors.stFailed : AtColors.paper,
          borderRadius: BorderRadius.circular(AtGlassRadii.pill),
          border: Border.all(color: AtColors.stFailed),
          boxShadow: AtGlassTokens.ambientShadow(elevated: false),
        ),
        child: Center(
          widthFactor: 1,
          heightFactor: 1,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: AtSpace.space4, vertical: AtSpace.space2),
            child: Text(
              notice.said,
              textAlign: TextAlign.center,
              style: (notice is EndRefusal ? AtText.mono : AtText.ui)
                  .copyWith(color: notice is EndActing ? AtColors.paper : AtColors.stFailed),
            ),
          ),
        ),
      );

  /// Fired, it swells a little as it goes.
  Widget _sweep(EndNotice notice, {required bool still}) => AnimatedBuilder(
        animation: Listenable.merge([_ring, _fill]),
        builder: (_, _) => Opacity(
          key: const ValueKey('end ring'),
          opacity: _ring.value,
          child: Transform.scale(
            scale: notice is EndActing && !still ? 1.08 - 0.08 * _ring.value : 1,
            child: CustomPaint(
              painter: EndRingPainter(share: _fill.value, band: AtColors.paper, fill: AtColors.stFailed),
            ),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final notice = _last;
    if (notice == null) return const SizedBox.shrink();
    final still = MediaQuery.disableAnimationsOf(context);
    Widget label = FadeTransition(opacity: _in, child: _label(notice));
    if (!still) label = ScaleTransition(scale: _in.drive(Tween(begin: 0.96, end: 1)), child: label);
    return Stack(
      children: [
        Positioned.fromRect(
          rect: Rect.fromCircle(center: notice.at, radius: endRingSize / 2),
          child: ExcludeSemantics(child: _sweep(notice, still: still)),
        ),
        Positioned.fill(
          child: CustomSingleChildLayout(
            delegate: _AboveFinger(notice.at),
            child: Semantics(
              container: true,
              liveRegion: notice is! EndHolding,
              label: notice.said,
              excludeSemantics: true,
              child: label,
            ),
          ),
        ),
      ],
    );
  }
}

/// The ring around the finger: a paper band, so it reads on any canvas, a
/// faint bed of [fill], and [share] of it filled, clockwise from the top.
class EndRingPainter extends CustomPainter {
  const EndRingPainter({required this.share, required this.band, required this.fill});

  final double share;
  final Color band;
  final Color fill;

  static const _radius = 60.0;

  @override
  void paint(Canvas canvas, Size size) {
    final ring = Rect.fromCircle(center: size.center(Offset.zero), radius: _radius);
    final stroke = Paint()..style = PaintingStyle.stroke;
    canvas.drawOval(
      ring,
      stroke
        ..strokeWidth = 16
        ..color = band,
    );
    canvas.drawOval(
      ring,
      stroke
        ..strokeWidth = 12
        ..color = fill.withValues(alpha: 0.16),
    );
    canvas.drawArc(
      ring,
      -math.pi / 2,
      2 * math.pi * share,
      false,
      stroke..color = fill,
    );
  }

  @override
  bool shouldRepaint(EndRingPainter old) => old.share != share || old.band != band || old.fill != fill;
}

/// The label above the finger, where the hand does not cover it; below only
/// when there is no room above. Clear of the sides.
class _AboveFinger extends SingleChildLayoutDelegate {
  const _AboveFinger(this.at);

  final Offset at;

  static const _side = 12.0;
  static const _rise = 128.0;
  static const _drop = 84.0;
  static const _room = 190.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      BoxConstraints(maxWidth: math.max(0, constraints.maxWidth - 2 * _side));

  @override
  Offset getPositionForChild(Size size, Size childSize) => Offset(
        (at.dx - childSize.width / 2).clamp(_side, math.max(_side, size.width - childSize.width - _side)),
        at.dy > _room ? at.dy - _rise : at.dy + _drop,
      );

  @override
  bool shouldRelayout(_AboveFinger old) => old.at != at;
}
