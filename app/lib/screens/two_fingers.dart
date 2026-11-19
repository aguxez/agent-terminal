/// Two fingers on the terminal: swiped up they open the switcher where there
/// is no zen message box (decisions Z and AR), moved sideways they switch
/// zen ⇄ raw, and pinched either way they zoom the raw view (Open Design
/// decision BB).
library;

import 'package:flutter/foundation.dart' show ValueChanged, VoidCallback;
import 'package:flutter/gestures.dart';

/// Owns any two fingers on the terminal and reports one gesture until the
/// first finger lifts. One finger is left to the scroll and drag recognizers.
///
/// It claims the fingers as soon as the second one lands: the scroll counts
/// both fingers against a phone's 8 dp slop, so waiting for movement lost
/// every race on a device. Which gesture it is gets decided once the fingers
/// pass [slop], in this order: their distance changing more than their
/// midpoint moves is a pinch, the midpoint moving more sideways than up or
/// down is a sideways swipe, the midpoint rising is a swipe up, and down is
/// none of them.
class TwoFingers extends OneSequenceGestureRecognizer {
  TwoFingers({super.debugOwner});

  /// Travel (the midpoint, or the fingers' distance) that decides the gesture.
  static const slop = 8.0;

  /// Off for panes with one view (shells): sideways there is nothing.
  bool canSide = true;

  /// On only while the raw view shows: zen has nothing to zoom.
  bool canZoom = false;

  /// Off while the zen message box shows: one finger swiped up from it opens
  /// the switcher instead.
  bool canSwipe = true;

  VoidCallback? onSwipeStart;

  /// Pixels the midpoint moved up since [onSwipeStart].
  ValueChanged<double>? onSwipeUpdate;

  /// Upward velocity in px/s when the first finger lifts.
  ValueChanged<double>? onSwipeEnd;

  VoidCallback? onSideStart;

  /// Pixels the midpoint moved right since [onSideStart] (negative: left).
  ValueChanged<double>? onSideUpdate;

  /// Rightward velocity in px/s when the first finger lifts.
  ValueChanged<double>? onSideEnd;

  /// The system took the fingers (a gesture of its own, palm rejection):
  /// nothing was let go, so nothing should switch.
  VoidCallback? onSideCancel;

  VoidCallback? onZoomStart;

  /// The fingers' distance over their distance at [onZoomStart], and their
  /// midpoint in global coordinates.
  void Function(double ratio, Offset focal)? onZoomUpdate;

  VoidCallback? onZoomEnd;

  final _at = <int, Offset>{};
  final _trackers = <int, VelocityTracker>{};
  Offset? _from;
  double _spanFrom = 0;
  _Mode _mode = _Mode.undecided;

  /// Lost this touch sequence; ignore it until every finger is up.
  bool _out = false;

  Offset get _mid => (_at.values.first + _at.values.last) / 2;
  double get _span => (_at.values.first - _at.values.last).distance;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    if (_out) return;
    if (_mode != _Mode.undecided) {
      resolvePointer(event.pointer, GestureDisposition.rejected);
      return;
    }
    if (_at.length == 2) {
      _sitOut();
      return;
    }
    _at[event.pointer] = event.position;
    _trackers[event.pointer] = VelocityTracker.withKind(event.kind)
      ..addPosition(event.timeStamp, event.position);
    if (_at.length == 2) {
      _from = _mid;
      _spanFrom = _span;
      resolve(GestureDisposition.accepted);
    }
  }

  @override
  void handleEvent(PointerEvent event) {
    final tracked = !_out && _at.containsKey(event.pointer);
    if (tracked && event is PointerMoveEvent) {
      _at[event.pointer] = event.position;
      _trackers[event.pointer]!.addPosition(event.timeStamp, event.position);
      _moved();
    } else if (tracked && (event is PointerUpEvent || event is PointerCancelEvent)) {
      final lifted = event is PointerUpEvent;
      switch (_mode) {
        case _Mode.swipe:
          final up = -_velocity().dy;
          _finish();
          onSwipeEnd?.call(lifted ? up : 0);
        case _Mode.side:
          final right = _velocity().dx;
          _finish();
          if (lifted) {
            onSideEnd?.call(right);
          } else {
            onSideCancel?.call();
          }
        case _Mode.zoom:
          _finish();
          onZoomEnd?.call();
        case _Mode.undecided:
          _at.remove(event.pointer);
          _trackers.remove(event.pointer);
          _from = null;
      }
    }
    stopTrackingIfPointerNoLongerDown(event);
  }

  /// The midpoint's velocity: the mean of both fingers'.
  Offset _velocity() =>
      _trackers.values.map((t) => t.getVelocity().pixelsPerSecond).reduce((a, b) => a + b) /
      _trackers.length.toDouble();

  void _moved() {
    final from = _from;
    if (from == null) return;
    final d = _mid - from;
    switch (_mode) {
      case _Mode.swipe:
        onSwipeUpdate?.call(-d.dy);
        return;
      case _Mode.side:
        onSideUpdate?.call(d.dx);
        return;
      case _Mode.zoom:
        onZoomUpdate?.call(_spanFrom > 0 ? _span / _spanFrom : 1, _mid);
        return;
      case _Mode.undecided:
        break;
    }
    final spread = (_span - _spanFrom).abs();
    if (d.distance < slop && spread < slop) return;
    if (spread >= slop && spread > d.distance) {
      // In zen there is nothing to zoom; the fingers stay ours all the same.
      if (!canZoom) {
        _out = true;
        return;
      }
      _mode = _Mode.zoom;
      _spanFrom = _span;
      onZoomStart?.call();
      return;
    }
    if (d.dx.abs() > d.dy.abs()) {
      if (!canSide) {
        _out = true;
        return;
      }
      // Tracked from here, so the view does not jump by the slop.
      _mode = _Mode.side;
      _from = _mid;
      onSideStart?.call();
      return;
    }
    if (!canSwipe || d.dy >= 0) {
      // Down, or up where the message box takes the swipe: nothing, and the fingers stay ours.
      _out = true;
      return;
    }
    _mode = _Mode.swipe;
    _from = _mid;
    onSwipeStart?.call();
  }

  void _finish() {
    _mode = _Mode.undecided;
    _out = true;
  }

  void _sitOut() {
    _out = true;
    resolve(GestureDisposition.rejected);
  }

  @override
  void rejectGesture(int pointer) {
    // Another recognizer owns one of the fingers: no gesture.
    if (_mode == _Mode.undecided) _out = true;
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    _at.clear();
    _trackers.clear();
    _from = null;
    _spanFrom = 0;
    _mode = _Mode.undecided;
    _out = false;
  }

  @override
  String get debugDescription => 'two fingers';
}

enum _Mode { undecided, swipe, side, zoom }
