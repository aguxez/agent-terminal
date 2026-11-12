/// Two fingers swiped up (decision Z): the terminal's way into the switcher.
library;

import 'package:flutter/foundation.dart' show ValueChanged, VoidCallback;
import 'package:flutter/gestures.dart';

/// Claims a two-finger upward swipe and reports it until the first finger
/// lifts. Anything else (one finger, two fingers going down or sideways, a
/// third finger before it starts) is left to the scroll and drag recognizers.
class TwoFingerSwipeUp extends OneSequenceGestureRecognizer {
  TwoFingerSwipeUp({super.debugOwner});

  /// Midpoint travel that claims the gesture. A drag's slop adds up both
  /// fingers' movement (18 px), so this must stay under half of it to win.
  static const slop = 8.0;

  VoidCallback? onStart;

  /// Pixels the midpoint moved up since [onStart].
  ValueChanged<double>? onUpdate;

  /// Upward velocity in px/s when the first finger lifts.
  ValueChanged<double>? onEnd;

  final _at = <int, Offset>{};
  final _trackers = <int, VelocityTracker>{};
  Offset? _from;
  bool _engaged = false;

  /// Lost this touch sequence; ignore it until every finger is up.
  bool _out = false;

  Offset get _mid => (_at.values.first + _at.values.last) / 2;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    super.addAllowedPointer(event);
    if (_out) return;
    if (_engaged) {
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
    if (_at.length == 2) _from = _mid;
  }

  @override
  void handleEvent(PointerEvent event) {
    final tracked = !_out && _at.containsKey(event.pointer);
    if (tracked && event is PointerMoveEvent) {
      _at[event.pointer] = event.position;
      _trackers[event.pointer]!.addPosition(event.timeStamp, event.position);
      _moved();
    } else if (tracked && (event is PointerUpEvent || event is PointerCancelEvent)) {
      if (_engaged) {
        final up = -_trackers.values
                .map((t) => t.getVelocity().pixelsPerSecond.dy)
                .reduce((a, b) => a + b) /
            _trackers.length;
        _engaged = false;
        _out = true;
        onEnd?.call(event is PointerUpEvent ? up : 0);
      } else {
        _at.remove(event.pointer);
        _trackers.remove(event.pointer);
        _from = null;
      }
    }
    stopTrackingIfPointerNoLongerDown(event);
  }

  void _moved() {
    final from = _from;
    if (from == null) return;
    final d = _mid - from;
    if (_engaged) {
      onUpdate?.call(-d.dy);
      return;
    }
    if (d.distance < slop) return;
    if (-d.dy <= d.dx.abs()) {
      _sitOut();
      return;
    }
    _engaged = true;
    _from = _mid;
    resolve(GestureDisposition.accepted);
    onStart?.call();
  }

  void _sitOut() {
    _out = true;
    resolve(GestureDisposition.rejected);
  }

  @override
  void rejectGesture(int pointer) {
    // Another recognizer owns one of the fingers: not a switch.
    if (!_engaged) _out = true;
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    _at.clear();
    _trackers.clear();
    _from = null;
    _engaged = false;
    _out = false;
  }

  @override
  String get debugDescription => 'two-finger swipe up';
}
