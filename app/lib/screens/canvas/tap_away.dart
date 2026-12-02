/// A tap outside a field on the canvas, told apart from what else a finger does
/// there: only the tap ends the typing, so a pan or a pinch keeps the keyboard.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';

import 'canvas_gesture.dart' show canvasSlop;

/// Fed a field's `onTapOutside` and `onTapUpOutside`.
class TapAway {
  TapAway({required this.onTap, required this.caught});

  final VoidCallback onTap;

  /// Whether a touch was spent catching the canvas in motion.
  final bool Function(int pointer) caught;

  final _from = <int, Offset>{};
  bool _spoiled = false;

  void down(PointerDownEvent event) {
    // A screen reader's activation: a down with no pointer, and no up to come.
    if (event.pointer == 0) {
      onTap();
      return;
    }
    _spoiled = _from.isNotEmpty || caught(event.pointer);
    _from[event.pointer] = event.position;
    GestureBinding.instance.pointerRouter.addRoute(event.pointer, _watch);
  }

  void up(PointerUpEvent event) {
    final from = _from[event.pointer];
    if (from != null && !_spoiled && !_moved(from, event)) onTap();
  }

  static bool _moved(Offset from, PointerEvent event) => (event.position - from).distance > canvasSlop;

  void _watch(PointerEvent event) {
    final from = _from[event.pointer];
    if (from == null) return;
    if (event is PointerMoveEvent) {
      _spoiled = _spoiled || _moved(from, event);
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      _forget(event.pointer);
    }
  }

  void _forget(int pointer) {
    _from.remove(pointer);
    GestureBinding.instance.pointerRouter.removeRoute(pointer, _watch);
  }

  void dispose() => [..._from.keys].forEach(_forget);
}
