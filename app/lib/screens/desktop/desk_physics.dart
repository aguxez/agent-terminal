/// The desk's gesture physics (decision CQ): the spring that lands a drag, the
/// resistance past an edge, the pointer's speed and where a release goes.
library;

import 'dart:math' as math;

import 'package:flutter/physics.dart';

const double deskRailMax = 248;
const double deskRailMin = 64;
const double deskRailMid = 156;
const double deskPaneMin = 360;
const double deskPaneMaxCap = 880;
const double deskCanvasMin = 420;

/// Critically damped, so nothing that lands bounces.
final SpringDescription deskSpring = SpringDescription(mass: 1, stiffness: 500, damping: 2 * math.sqrt(500));

/// Landed once nothing can be seen to move.
const Tolerance deskTolerance = Tolerance(distance: 0.5, velocity: 20);

/// Past an edge the element follows less the further it is pulled.
double deskRubber(double over, double dim) => over <= 0 ? 0 : (dim * over * 0.55) / (dim + over * 0.55);

/// Velocities are in logical pixels per second, positive to the right.
bool deskPaneDismisses({required double offset, required double width, required double velocity}) =>
    offset > width * 0.4 || (velocity > 500 && offset > 8);

/// A flick decides by its direction, a slow drag by the middle.
bool deskRailSnapsOpen({required double width, required double velocity}) =>
    velocity.abs() > 400 ? velocity > 0 : width > deskRailMid;

double deskPaneMaxWidth(double windowWidth, double railWidth) =>
    math.max(deskPaneMin, math.min(deskPaneMaxCap, windowWidth - railWidth - deskCanvasMin));

/// The pointer's speed over its last 80ms; one that stopped before letting go
/// has none.
final class DeskVelocity {
  final List<(Duration, double)> _samples = [];

  void add(Duration time, double x) {
    _samples.add((time, x));
    while (_samples.length > 2 && time - _samples.first.$1 > const Duration(milliseconds: 80)) {
      _samples.removeAt(0);
    }
  }

  double at(Duration now) {
    if (_samples.length < 2 || now - _samples.last.$1 > const Duration(milliseconds: 60)) return 0;
    final (t0, x0) = _samples.first;
    final (t1, x1) = _samples.last;
    final span = (t1 - t0).inMicroseconds;
    return span > 0 ? (x1 - x0) * Duration.microsecondsPerSecond / span : 0;
  }
}
