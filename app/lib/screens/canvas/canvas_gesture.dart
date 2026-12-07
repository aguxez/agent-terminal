/// The canvas's one gesture: a finger pans, two zoom, and what is under them
/// stays under them. It claims the touch at the first [canvasSlop] px, at once
/// for a second finger or for a touch that catches the canvas in motion; a
/// touch that does neither is left to taps.
///
/// A finger that moves pans, wherever it came down. What it rests on first says
/// what else it does: resting on a note lifts it, and moving then carries it.
/// The note is gathered once, by letting go of it or by resting on to
/// [canvasGather] with the finger still down. Resting on bare ground and then
/// moving gathers with a rectangle; resting on to [canvasVoice] without moving
/// is listened to until the finger lifts. A second finger puts back whatever
/// the first held and pinches.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';

const canvasSlop = 8.0;

/// How long after it came down a finger still resting on a note gathers it.
const canvasGather = Duration(milliseconds: 1000);

/// How long a finger rests on open canvas before it is listened to.
const canvasVoice = Duration(milliseconds: 1000);

/// How long two fingers rest still on the canvas before a 1-on-1 lead session
/// opens.
const canvasSessionHold = Duration(milliseconds: 1000);

/// What a finger that lands somewhere may do there: [none] leaves the touch to
/// what is under it, [canvas] only moves the canvas, [note] lifts a note (which
/// can also be gathered by resting), [item] lifts any other canvas component to
/// move it, and [open] is open canvas seen from far, where resting is listened
/// to but gathers nothing.
enum CanvasGrab { none, canvas, note, item, ground, open }

enum _Mode { idle, pan, carry, held, gathered, armed, voice, twoIdle, twoArmed, twoHeld }

class CanvasGesture extends OneSequenceGestureRecognizer {
  CanvasGesture({super.debugOwner});

  /// A finger came down; true when it caught the canvas in motion.
  bool Function(PointerDownEvent event) onTouch = _no;

  CanvasGrab Function(Offset at) grabs = _canvas;

  /// A finger lifted where it came down: true keeps the tap from what is under
  /// it.
  bool Function(Offset at) spends = _spendsNothing;

  /// How long a finger rests before it takes hold.
  Duration hold = kLongPressTimeout;
  Duration gather = canvasGather;
  Duration voice = canvasVoice;
  Duration sessionHold = canvasSessionHold;

  /// Whether a finger resting on open canvas would be listened to.
  bool Function() speaks = _never;

  /// Whether holding two fingers still on the canvas starts a 1-on-1 session.
  bool Function() canTwoFingerHold = _never;

  /// Two fingers rested past [hold] at midpoint [focal] without moving.
  ValueChanged<Offset> onTwoFingerArm = _none;

  /// Two fingers that were armed moved, lifted, or gained a third finger before
  /// [sessionHold].
  VoidCallback onTwoFingerCancel = _noop;

  /// Two fingers rested still on the canvas for [sessionHold] at midpoint [focal].
  ValueChanged<Offset> onTwoFingerHold = _none;

  /// A finger rested on open canvas at [at] without moving: it is listened to.
  ValueChanged<Offset> onVoice = _none;

  /// The finger that was listened to lifted; [kept] is false when the touch
  /// was taken away or a second finger came down.
  ValueChanged<bool> onSaid = _unheard;

  /// The fingers changed: what follows is measured from [focal] and the camera
  /// as it is now.
  void Function(Offset focal) onAnchor = _none;
  void Function(Offset focal, double spread) onMove = _nowhere;

  /// The last finger left a canvas it had taken, going [velocity] px/s;
  /// [focal] is where it let go, and [kept] is false when the touch was taken
  /// away.
  void Function(Offset focal, Offset velocity, bool kept) onRelease = _released;

  /// A finger rested at [from] and takes hold: of the note under it, or of
  /// open canvas, where what it does next says what it meant.
  void Function(Offset from, CanvasGrab grab) onLift = _nothing;
  void Function(Offset at) onCarry = _none;

  /// A lifted note that has not moved is gathered: its finger rested on to
  /// [gather] and is still [down], or let go before that.
  void Function(Offset at, bool down) onGather = _gathers;

  /// What was held is put down, its finger going [velocity]; [kept] is false
  /// when it goes back where it was: the touch was taken away, a second finger
  /// came down, or it was let go where it had already been gathered.
  void Function(Offset at, Offset velocity, bool kept) onDrop = _dropped;

  static bool _no(PointerDownEvent event) => false;
  static bool _never() => false;
  static void _noop() {}
  static void _unheard(bool kept) {}
  static CanvasGrab _canvas(Offset at) => CanvasGrab.canvas;
  static bool _spendsNothing(Offset at) => false;
  static void _none(Offset focal) {}
  static void _nowhere(Offset focal, double spread) {}
  static void _released(Offset focal, Offset velocity, bool kept) {}
  static void _nothing(Offset from, CanvasGrab grab) {}
  static void _gathers(Offset at, bool down) {}
  static void _dropped(Offset at, Offset velocity, bool kept) {}

  final _fingers = <int, Offset>{};
  final _twoFrom = <int, Offset>{};
  final _samples = <(Duration, Offset)>[];
  Offset _from = Offset.zero;
  double _span = 0;
  bool _claimed = false;
  _Mode _mode = _Mode.idle;
  CanvasGrab _grab = CanvasGrab.canvas;
  Timer? _resting;

  Offset get _focal => _fingers.values.reduce((a, b) => a + b) / _fingers.length.toDouble();

  /// How far apart the fingers stand, on average from their middle.
  double get _spread {
    final focal = _focal;
    return _fingers.values.fold(0.0, (sum, at) => sum + (at - focal).distance) / _fingers.length;
  }

  void _anchor(Duration time) {
    _span = _fingers.length > 1 ? _spread : 0;
    _samples
      ..clear()
      ..add((time, _focal));
    onAnchor(_focal);
  }

  @override
  void addAllowedPointer(PointerDownEvent event) {
    final first = _fingers.isEmpty;
    if (first) {
      final caught = onTouch(event);
      _grab = caught ? CanvasGrab.canvas : grabs(event.localPosition);
      if (_grab == CanvasGrab.none) return;
      startTrackingPointer(event.pointer, event.transform);
      _fingers[event.pointer] = event.localPosition;
      _twoFrom.clear();
      _claimed = false;
      _mode = _Mode.idle;
      _from = event.localPosition;
      _anchor(event.timeStamp);
      if (caught) {
        _claim();
      } else if (_grab != CanvasGrab.canvas) {
        _resting = Timer(hold, _rest);
      }
    } else {
      startTrackingPointer(event.pointer, event.transform);
      final wasTwoArmed = _mode == _Mode.twoArmed;
      final freshTwo = _mode == _Mode.idle && _fingers.length == 1 && canTwoFingerHold();
      _unrest();
      if (_mode == _Mode.voice) {
        onSaid(false);
      } else if (_mode case _Mode.carry || _Mode.held || _Mode.gathered || _Mode.armed) {
        onDrop(_focal, Offset.zero, false);
      } else if (wasTwoArmed) {
        onTwoFingerCancel();
      }
      _fingers[event.pointer] = event.localPosition;
      if (freshTwo) {
        _twoFrom
          ..clear()
          ..addAll(_fingers);
        _mode = _Mode.twoIdle;
        _resting = Timer(hold, _twoRest);
      } else if (_mode != _Mode.twoHeld) {
        _twoFrom.clear();
        _mode = _Mode.pan;
      }
      _anchor(event.timeStamp);
      _claim();
    }
  }

  void _unrest() {
    _resting?.cancel();
    _resting = null;
  }

  void _rest() {
    _resting = null;
    if (_mode != _Mode.idle || _fingers.length != 1) return;
    final heard = (_grab == CanvasGrab.ground || _grab == CanvasGrab.open) && speaks();
    // Far out and with nothing to listen, a rest is still the canvas's.
    if (_grab == CanvasGrab.open && !heard) return;
    _claim();
    if (heard) {
      _mode = _Mode.armed;
      _resting = Timer(voice - hold, _listen);
    } else if (_grab == CanvasGrab.ground) {
      _mode = _Mode.carry;
    } else if (_grab == CanvasGrab.item) {
      _mode = _Mode.held;
    } else {
      _mode = _Mode.held;
      _resting = Timer(gather - hold, _restOn);
    }
    onLift(_from, _grab);
  }

  void _listen() {
    _resting = null;
    _mode = _Mode.voice;
    onVoice(_from);
  }

  void _restOn() {
    _resting = null;
    _mode = _Mode.gathered;
    onGather(_from, true);
  }

  void _twoRest() {
    _resting = null;
    if (_mode != _Mode.twoIdle || _fingers.length != 2) return;
    _mode = _Mode.twoArmed;
    final remaining = sessionHold > hold ? sessionHold - hold : Duration.zero;
    _resting = Timer(remaining, _twoFire);
    onTwoFingerArm(_focal);
  }

  void _twoFire() {
    _resting = null;
    if (_mode != _Mode.twoArmed || _fingers.length != 2) return;
    _mode = _Mode.twoHeld;
    _twoFrom.clear();
    onTwoFingerHold(_focal);
  }

  /// Takes every finger tracked so far, each one's arena being its own.
  void _claim() {
    _claimed = true;
    resolve(GestureDisposition.accepted);
  }

  @override
  void handleEvent(PointerEvent event) {
    if (!_fingers.containsKey(event.pointer)) return;
    if (event is PointerMoveEvent) {
      _fingers[event.pointer] = event.localPosition;
      if (_mode == _Mode.idle) {
        if ((event.localPosition - _from).distance <= canvasSlop) return;
        _unrest();
        _claim();
        _mode = _Mode.pan;
      } else if (_mode case _Mode.held || _Mode.gathered) {
        if ((event.localPosition - _from).distance <= canvasSlop) return;
        _unrest();
        _mode = _Mode.carry;
      } else if (_mode == _Mode.armed) {
        if ((event.localPosition - _from).distance <= canvasSlop) return;
        _unrest();
        if (_grab == CanvasGrab.ground) {
          _mode = _Mode.carry;
        } else {
          onDrop(_from, Offset.zero, false);
          _mode = _Mode.pan;
        }
      } else if (_mode == _Mode.voice) {
        // What is being said stays where it was begun.
        return;
      } else if (_mode case _Mode.twoIdle || _Mode.twoArmed) {
        final start = _twoFrom[event.pointer];
        if (start != null && (event.localPosition - start).distance <= canvasSlop) return;
        final armed = _mode == _Mode.twoArmed;
        _unrest();
        _twoFrom.clear();
        _mode = _Mode.pan;
        if (armed) onTwoFingerCancel();
      } else if (_mode == _Mode.twoHeld) {
        return;
      }
      final focal = _focal;
      _samples.add((event.timeStamp, focal));
      while (_samples.length > 2 && event.timeStamp - _samples.first.$1 > const Duration(milliseconds: 100)) {
        _samples.removeAt(0);
      }
      if (_mode == _Mode.carry) {
        onCarry(focal);
      } else {
        onMove(focal, _span > 0 ? math.max(_spread, 1) / _span : 1);
      }
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      final focal = _focal;
      final kept = event is PointerUpEvent;
      _fingers.remove(event.pointer);
      _twoFrom.remove(event.pointer);
      stopTrackingPointer(event.pointer);
      if (_fingers.isNotEmpty) {
        if (_mode case _Mode.twoIdle || _Mode.twoArmed) {
          final armed = _mode == _Mode.twoArmed;
          _unrest();
          _twoFrom.clear();
          _mode = _Mode.pan;
          if (armed) onTwoFingerCancel();
        }
        // The fingers left carry on from where the canvas is.
        if (_mode != _Mode.twoHeld) _anchor(event.timeStamp);
        return;
      }
      _unrest();
      _twoFrom.clear();
      final mode = _mode;
      _mode = _Mode.idle;
      switch (mode) {
        case _Mode.carry:
          onDrop(focal, kept ? _velocity(event.timeStamp) : Offset.zero, kept);
        case _Mode.held:
          if (kept && _grab == CanvasGrab.note) onGather(focal, false);
          onDrop(focal, Offset.zero, false);
        case _Mode.gathered || _Mode.armed:
          onDrop(focal, Offset.zero, false);
        case _Mode.voice:
          onSaid(kept);
        case _Mode.twoArmed:
          onTwoFingerCancel();
        case _Mode.twoIdle || _Mode.twoHeld:
          break;
        case _Mode.idle || _Mode.pan:
          if (_claimed) {
            onRelease(focal, kept ? _velocity(event.timeStamp) : Offset.zero, kept);
          } else {
            // The canvas never moved, so there is nothing to let go of: settling
            // it would slide it from under a second tap.
            resolve(kept && spends(focal) ? GestureDisposition.accepted : GestureDisposition.rejected);
          }
      }
    }
  }

  /// The focal point's speed over its last 100 ms, px/s; zero once it rested.
  Offset _velocity(Duration now) {
    if (_samples.length < 2 || now - _samples.last.$1 > const Duration(milliseconds: 80)) return Offset.zero;
    final (t0, from) = _samples.first;
    final (t1, to) = _samples.last;
    final seconds = (t1 - t0).inMicroseconds / Duration.microsecondsPerSecond;
    return seconds <= 0 ? Offset.zero : (to - from) / seconds;
  }

  @override
  void acceptGesture(int pointer) {}

  @override
  void rejectGesture(int pointer) {
    if (_fingers.remove(pointer) == null) return;
    _twoFrom.remove(pointer);
    stopTrackingPointer(pointer);
    if (_fingers.isEmpty) {
      final armed = _mode == _Mode.twoArmed;
      _unrest();
      _twoFrom.clear();
      _mode = _Mode.idle;
      if (armed) onTwoFingerCancel();
    }
  }

  @override
  void didStopTrackingLastPointer(int pointer) {}

  @override
  void dispose() {
    _unrest();
    super.dispose();
  }

  @override
  String get debugDescription => 'canvas';
}
