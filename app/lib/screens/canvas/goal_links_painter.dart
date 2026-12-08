/// Animated dashed lines connecting linked goals on the workspace canvas
/// (goal #15707). Paints in screen space from live world rects so panning,
/// zooming, settling, and dragging a goal keep the union attached 1:1.
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../../state/canvas_camera.dart';
import '../../state/canvas_model.dart';
import 'goal_region.dart' show lensDim, lensShows;

typedef LinkCurve = ({Offset start, Offset c1, Offset c2, Offset end});

/// Facing-edge anchor points and cubic control points between two goal rects.
LinkCurve linkCurve(Rect a, Rect b) {
  final dx = b.center.dx - a.center.dx;
  final dy = b.center.dy - a.center.dy;
  final horizGap = a.right <= b.left
      ? b.left - a.right
      : b.right <= a.left
          ? a.left - b.right
          : -1.0;
  final vertGap = a.bottom <= b.top
      ? b.top - a.bottom
      : b.bottom <= a.top
          ? a.top - b.bottom
          : -1.0;
  final horizontal = horizGap >= 0 && (vertGap < 0 || dx.abs() >= dy.abs()) || (horizGap < 0 && vertGap < 0 && dx.abs() >= dy.abs());
  if (horizontal) {
    final leftToRight = dx >= 0;
    final start = Offset(leftToRight ? a.right : a.left, a.center.dy);
    final end = Offset(leftToRight ? b.left : b.right, b.center.dy);
    final pull = ((end.dx - start.dx).abs() * 0.42).clamp(24.0, 96.0);
    final dir = leftToRight ? 1.0 : -1.0;
    return (
      start: start,
      c1: Offset(start.dx + pull * dir, start.dy),
      c2: Offset(end.dx - pull * dir, end.dy),
      end: end,
    );
  }
  final topToBottom = dy >= 0;
  final start = Offset(a.center.dx, topToBottom ? a.bottom : a.top);
  final end = Offset(b.center.dx, topToBottom ? b.top : b.bottom);
  final pull = ((end.dy - start.dy).abs() * 0.42).clamp(24.0, 96.0);
  final dir = topToBottom ? 1.0 : -1.0;
  return (
    start: start,
    c1: Offset(start.dx, start.dy + pull * dir),
    c2: Offset(end.dx, end.dy - pull * dir),
    end: end,
  );
}

class GoalLinksPainter extends CustomPainter {
  GoalLinksPainter({
    required this.links,
    required this.rectOf,
    required this.stateOf,
    required this.camera,
    required this.settle,
    required this.carry,
    required this.phase,
    required this.handover,
    required this.lens,
    required this.color,
    required this.still,
  }) : super(repaint: Listenable.merge([camera, settle, carry, phase, handover, lens]));

  final List<({String a, String b})> links;
  final Rect? Function(String goalId) rectOf;
  final CanvasGoalState? Function(String goalId) stateOf;
  final ValueListenable<Camera> camera;
  final Animation<double> settle;
  final ValueListenable<Offset> carry;
  final Animation<double> phase;
  final ValueListenable<Handover> handover;
  final ValueListenable<CanvasLens> lens;
  final Color color;
  final bool still;

  @override
  void paint(Canvas canvas, Size size) {
    if (links.isEmpty) return;
    final cam = camera.value;
    final far = handover.value.isFar;
    final activeLens = lens.value;
    final scale = cam.scale;
    final dashLen = (10.0 * scale).clamp(5.0, 14.0);
    final gapLen = (7.0 * scale).clamp(4.0, 10.0);
    final period = dashLen + gapLen;
    final strokeWidth = (2.2 * scale).clamp(1.4, 3.0);
    final dotRadius = (3.0 * scale).clamp(2.0, 4.0);
    final offset = still ? 0.0 : phase.value * period;
    final view = (Offset.zero & size).inflate(48);

    for (final link in links) {
      final ra = rectOf(link.a);
      final rb = rectOf(link.b);
      if (ra == null || rb == null) continue;
      final curve = linkCurve(ra, rb);
      final s0 = cam.toScreen(curve.start);
      final s1 = cam.toScreen(curve.c1);
      final s2 = cam.toScreen(curve.c2);
      final s3 = cam.toScreen(curve.end);
      final bounds = Rect.fromPoints(s0, s3).inflate(24);
      if (!bounds.overlaps(view)) continue;

      final sa = stateOf(link.a);
      final sb = stateOf(link.b);
      final shown = !far || ((sa == null || lensShows(activeLens, sa)) && (sb == null || lensShows(activeLens, sb)));
      final alpha = (shown ? 0.85 : 0.85 * lensDim);
      final paint = Paint()
        ..color = color.withValues(alpha: alpha)
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round;

      final path = Path()
        ..moveTo(s0.dx, s0.dy)
        ..cubicTo(s1.dx, s1.dy, s2.dx, s2.dy, s3.dx, s3.dy);

      for (final metric in path.computeMetrics()) {
        final total = metric.length;
        if (total <= 0) continue;
        var dist = -period + (offset % period);
        while (dist < total) {
          final start = math.max(0.0, dist);
          final end = math.min(total, dist + dashLen);
          if (end > start) {
            canvas.drawPath(metric.extractPath(start, end), paint);
          }
          dist += period;
        }
      }

      final dotPaint = Paint()
        ..color = color.withValues(alpha: alpha)
        ..style = PaintingStyle.fill;
      canvas
        ..drawCircle(s0, dotRadius, dotPaint)
        ..drawCircle(s3, dotRadius, dotPaint);
    }
  }

  @override
  bool shouldRepaint(GoalLinksPainter old) =>
      !listEquals(old.links, links) ||
      old.color != color ||
      old.still != still ||
      old.camera != camera ||
      old.phase != phase;
}
