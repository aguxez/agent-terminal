/// What moves the canvas when no finger does: a fling's momentum and the
/// flights of `fit` and the head's count. A finger stops either where it is.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

import '../../design/tokens.dart';
import '../../state/canvas_camera.dart';
import '../../state/canvas_layout.dart';

/// BB's critically damped spring.
final canvasSpring = SpringDescription.withDampingRatio(mass: 1, stiffness: 500);

/// What a flight runs over: 0 to 1, leaving at [velocity] ways a second.
Simulation springProgress([double velocity = 0]) =>
    SpringSimulation(canvasSpring, 0, 1, velocity, tolerance: const Tolerance(distance: 0.001, velocity: 0.01));

/// How much of a fling's speed is left after a second: 0.995 each millisecond.
final _drag = math.pow(0.995, 1000).toDouble();

/// Seconds' worth of its release speed a whole fling covers.
final _coast = -1 / math.log(_drag);

/// A release slower than this stays where it was let go, px/s.
const flingFrom = 50.0;
const _flingRest = 20.0;
const _flingMost = 8000.0;

/// Below this the loose notes read as their pile, and the farthest `fit` then
/// comes in so the pile stays one.
const _pileFrom = 0.85;
const _farFit = 0.69;

/// Seconds' worth of the release speed a fling has covered after a time.
final class _Glide extends Simulation {
  _Glide(this.speed);

  final double speed;

  @override
  double x(double time) => (math.pow(_drag, time) - 1) / math.log(_drag);

  @override
  double dx(double time) => math.pow(_drag, time).toDouble();

  @override
  bool isDone(double time) => speed * dx(time) < _flingRest;
}

class CanvasController {
  CanvasController(TickerProvider vsync) : _run = AnimationController.unbounded(vsync: vsync) {
    _run.addListener(_step);
  }

  final AnimationController _run;
  final camera = ValueNotifier<Camera>(const Camera());
  final handover = ValueNotifier<Handover>(const Handover());
  final lens = ValueNotifier<CanvasLens>(CanvasLens.all);

  /// The surface's size, and what is placed on it, as last laid out.
  Size viewport = Size.zero;
  CanvasLayout layout = const CanvasLayout();

  Camera Function(double progress)? _path;
  Camera? _flight;

  /// A fling or a flight is under way: a finger that lands now catches it.
  bool get moving => _run.isAnimating;

  /// Where the camera comes to rest: a flight's end, or where it stands; null
  /// while a fling is still finding out.
  Camera? get restingAt => moving ? _flight : camera.value;

  void jump(Camera to) {
    camera.value = to;
    handover.value = Handover.at(to.scale);
  }

  /// The finger takes the camera as it is drawn now.
  void stop() {
    _run.stop();
    _path = null;
    _flight = null;
  }

  void _step() {
    final path = _path;
    if (path != null) jump(path(_run.value));
  }

  /// What a pan at [scale] keeps in view.
  Rect contentAt(double scale) => Handover.at(scale).isFar ? layout.farBounds : layout.bounds;

  /// [camera], or the nearest that still shows the workspace.
  Camera kept(Camera camera) => keptInView(camera, contentAt(camera.scale), viewport);

  /// To [to] on the spring, leaving at [velocity] px/s where a finger threw it;
  /// at once where the system asks for less motion.
  void flyTo(Camera to, {required bool still, Offset velocity = Offset.zero}) {
    stop();
    if (still) {
      jump(to);
      return;
    }
    final from = camera.value;
    final way = to.offset - from.offset;
    final far = way.distanceSquared;
    final thrown = far < 1 ? 0.0 : (velocity.dx * way.dx + velocity.dy * way.dy) / far;
    _run.value = 0;
    _path = (p) => Camera.lerp(from, to, p);
    _flight = to;
    unawaited(_run.animateWith(springProgress(thrown)).then((_) => jump(to)));
  }

  /// The momentum of a release going [velocity] px/s. Past an edge, or on its
  /// way there, the spring takes it back to the edge instead.
  void fling(Offset velocity, {required bool still}) {
    stop();
    final from = camera.value;
    final past = kept(from) != from;
    final drawn = past ? velocity * panGive : velocity;
    final speed = drawn.distance;
    final coasts = !still && speed >= flingFrom;
    final capped = speed > _flingMost ? drawn * (_flingMost / speed) : drawn;
    final end = coasts ? from.translated(capped * _coast) : from;
    final edge = kept(end);
    if (past || edge != end) {
      flyTo(edge, still: still, velocity: coasts ? capped : Offset.zero);
      return;
    }
    if (!coasts) return;
    _run.value = 0;
    _path = (travelled) => from.translated(capped * travelled);
    unawaited(_run.animateWith(_Glide(capped.distance)));
  }

  /// The camera that shows the whole workspace. Where that is far away, the
  /// loose notes are their pile, so it frames that instead of each of them.
  Camera get whole {
    final all = fitCamera(layout.bounds, viewport);
    if (all.scale >= _pileFrom) return all;
    return layout.pile == null ? _underLens(layout.bounds) : _underLens(layout.farBounds, most: _farFit);
  }

  /// From far away the lens stands over the top, so [bounds] is framed under it.
  Camera _underLens(Rect bounds, {double most = 1}) {
    const band = AtSpace.space3 + AtSizes.hit;
    return fitCamera(bounds, Size(viewport.width, viewport.height - band), most: most).translated(const Offset(0, band));
  }

  /// The whole workspace.
  void fit({required bool still}) => flyTo(whole, still: still);

  /// To the loose notes, at full size.
  void toPile({required bool still}) {
    if (layout.looseAt case final at?) flyTo(Camera.placing(at, const Offset(16, 16), 1), still: still);
  }

  void zoomInto(String goal, {required bool still}) {
    final region = layout.regions[goal];
    if (region != null) flyTo(regionCamera(region, viewport), still: still);
  }

  /// To [goal]'s task row [row], or its head.
  void reveal(String goal, {int? row, List<bool>? isFold, double down = 0.3, required bool still}) {
    final region = layout.regions[goal];
    if (region == null) return;
    final target = row == null
        ? Offset(region.center.dx, region.top + layout.metrics.headHeight / 2)
        : (isFold != null ? layout.metrics.rowAt(isFold, row) : layout.metrics.row(row)).center + region.topLeft;
    flyTo(pointCamera(camera.value, target, viewport, down: down), still: still);
  }

  void revealAgent(String pane, {double down = 0.3, required bool still}) {
    final tile = layout.agents[pane];
    if (tile != null) flyTo(pointCamera(camera.value, tile.center, viewport, down: down), still: still);
  }

  void dispose() {
    _run.dispose();
    camera.dispose();
    handover.dispose();
    lens.dispose();
  }
}
