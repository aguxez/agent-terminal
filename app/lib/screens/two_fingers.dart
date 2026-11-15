/// Two fingers on the terminal: swiped up they open the switcher where there
/// is no zen message box (decisions Z and AR), pinched together they switch
/// zen ⇄ raw (decision AJ).
library;

import 'package:flutter/foundation.dart' show ValueChanged, VoidCallback;
import 'package:flutter/gestures.dart';

/// Owns any two fingers on the terminal and reports either an upward swipe or
/// a pinch until the first finger lifts. One finger is left to the scroll and
/// drag recognizers.
///
/// It claims the fingers as soon as the second one lands: the scroll counts
/// both fingers against a phone's 8 dp slop, so waiting for movement lost
/// every race on a device. Which gesture it is gets decided once the fingers
/// pass [slop]: closing faster than their midpoint rises is a pinch, the
/// midpoint rising is a swipe, anything else (down, sideways, spreading) is
/// neither.
class TwoFingers extends OneSequenceGestureRecognizer {
  TwoFingers({super.debugOwner});

  /// Travel (midpoint up, or the fingers closing) that decides the gesture.
  static const slop = 8.0;

  /// Off for panes with one view (shells): a pinch there is nothing.
  bool canPinch = true;

  /// Off while the zen message box shows: one finger swiped up from it opens
  /// the switcher instead.
  bool canSwipe = true;

  VoidCallback? onSwipeStart;

  /// Pixels the midpoint moved up since [onSwipeStart].
  ValueChanged<double>? onSwipeUpdate;

  /// Upward velocity in px/s when the first finger lifts.
  ValueChanged<double>? onSwipeEnd;

  VoidCallback? onPinchStart;

  /// The fingers' distance over their distance at [onPinchStart]: below 1
  /// while they close.
  ValueChanged<double>? onPinchUpdate;

  /// When the first finger lifts: how fast the fingers were closing in px/s,
  /// and that speed as a share of the starting distance per second.
  void Function(double closing, double ratioPerSecond)? onPinchEnd;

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
          final up = -_trackers.values
                  .map((t) => t.getVelocity().pixelsPerSecond.dy)
                  .reduce((a, b) => a + b) /
              _trackers.length;
          _finish();
          onSwipeEnd?.call(lifted ? up : 0);
        case _Mode.pinch:
          final closing = lifted ? _closing() : 0.0;
          final span = _spanFrom;
          _finish();
          onPinchEnd?.call(closing, span > 0 ? closing / span : 0);
        case _Mode.undecided:
          _at.remove(event.pointer);
          _trackers.remove(event.pointer);
          _from = null;
      }
    }
    stopTrackingIfPointerNoLongerDown(event);
  }

  /// How fast the two fingers approach each other, along the line between them.
  double _closing() {
    final ids = _at.keys.toList();
    final apart = _at[ids.first]! - _at[ids.last]!;
    if (apart.distance == 0) return 0;
    final along = apart / apart.distance;
    final relative = _trackers[ids.first]!.getVelocity().pixelsPerSecond -
        _trackers[ids.last]!.getVelocity().pixelsPerSecond;
    return -(relative.dx * along.dx + relative.dy * along.dy);
  }

  void _moved() {
    final from = _from;
    if (from == null) return;
    final d = _mid - from;
    switch (_mode) {
      case _Mode.swipe:
        onSwipeUpdate?.call(-d.dy);
        return;
      case _Mode.pinch:
        onPinchUpdate?.call(_spanFrom > 0 ? _span / _spanFrom : 1);
        return;
      case _Mode.undecided:
        break;
    }
    final closed = _spanFrom - _span;
    if (d.distance < slop && closed.abs() < slop) return;
    if (canPinch && closed >= slop && closed > -d.dy) {
      _mode = _Mode.pinch;
      _spanFrom = _span;
      onPinchStart?.call();
      return;
    }
    if (!canSwipe || -d.dy <= d.dx.abs()) {
      // Down, sideways or spreading: neither gesture, and the fingers stay ours.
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
    // Another recognizer owns one of the fingers: neither gesture.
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

enum _Mode { undecided, swipe, pinch }
