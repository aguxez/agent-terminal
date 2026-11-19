/// A double tap told from raw pointer events, outside the gesture arena: a
/// double-tap recognizer would hold every single tap back by the double-tap
/// timeout and race the scroll and the long press for each finger.
library;

import 'package:flutter/gestures.dart'
    show
        PointerCancelEvent,
        PointerDownEvent,
        PointerEvent,
        PointerUpEvent,
        kDoubleTapSlop,
        kDoubleTapTimeout,
        kLongPressTimeout,
        kTouchSlop;
import 'package:flutter/painting.dart' show Offset;

final class DoubleTapWatch {
  final _down = <int, ({Offset at, Duration time})>{};
  ({Offset at, Duration time})? _lastTap;

  /// Feeds one pointer event; returns where the second tap of a double tap
  /// landed, in the event's local coordinates, on the event that completes it.
  Offset? handle(PointerEvent event) {
    switch (event) {
      case PointerDownEvent():
        _down[event.pointer] = (at: event.localPosition, time: event.timeStamp);
        // A second finger is a pinch or a swipe, never a tap.
        if (_down.length > 1) _lastTap = null;
        return null;
      case PointerUpEvent():
        final down = _down.remove(event.pointer);
        if (down == null || _down.isNotEmpty) return null;
        final tap = (event.localPosition - down.at).distance < kTouchSlop &&
            event.timeStamp - down.time < kLongPressTimeout;
        if (!tap) {
          _lastTap = null;
          return null;
        }
        final last = _lastTap;
        if (last != null &&
            event.timeStamp - last.time < kDoubleTapTimeout &&
            (event.localPosition - last.at).distance < kDoubleTapSlop) {
          _lastTap = null;
          return event.localPosition;
        }
        _lastTap = (at: event.localPosition, time: event.timeStamp);
        return null;
      case PointerCancelEvent():
        _down.remove(event.pointer);
        _lastTap = null;
        return null;
      default:
        return null;
    }
  }
}
