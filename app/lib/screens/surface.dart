/// A swipe right across a level is Back (Open Design decisions BU, CH): it
/// carries the level 1:1 with the finger, ticks once at 40% of the way, lands
/// past it or on a flick, and an early release returns. This file holds the
/// rule, the recognizer and the pieces that let a scroller keep its own swipe.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'page_turn.dart';

/// The first this many px of a touch decide its axis, before a hold's 10px
/// cancel.
const surfaceLock = 8.0;

/// A swipe that went [share] of the way, [velocity] px/s along it, lands.
bool surfaceLands({required double share, required double velocity}) => share >= sideArmAt || velocity >= sideFlick;

/// Which way the touch is going once it has moved [surfaceLock] px: [dir] is
/// +1 for a swipe right and -1 for one left.
enum SwipeAxis { undecided, along, other }

SwipeAxis lockSwipe(Offset moved, {required int dir}) {
  if (math.max(moved.dx.abs(), moved.dy.abs()) < surfaceLock) return SwipeAxis.undecided;
  return moved.dx.abs() > moved.dy.abs() && moved.dx.sign == dir ? SwipeAxis.along : SwipeAxis.other;
}

/// What a swipe moves. The recognizer feeds it the finger's travel and, on
/// release, whether it lands; it never asks the finger anything again.
abstract interface class SurfaceGesture {
  /// Px already carried when the finger caught the surface in flight.
  double get carried;

  /// The finger is [travel] px along the swipe, from where it came down.
  void update(double travel);

  /// The finger let go going [velocity] px/s along the swipe.
  void settle({required bool lands, required double velocity});

  /// The system took the touch: nothing was let go, so nothing lands.
  void cancel();
}

/// One finger going [dir] sideways: it claims the touch at the first
/// [surfaceLock] px when they go that way and ticks once at the arming share.
/// A touch that goes any other way is left to scrolls and taps. [eitherWay]
/// claims both sides, with travel and velocity still measured along [dir].
class SurfaceSwipe extends OneSequenceGestureRecognizer {
  // A mouse drag selects text on a desktop; only a finger or pen swipes.
  SurfaceSwipe({
    required this.dir,
    this.eitherWay = false,
    super.debugOwner,
    super.supportedDevices = const {PointerDeviceKind.touch, PointerDeviceKind.stylus, PointerDeviceKind.invertedStylus},
  });

  final int dir;
  final bool eitherWay;

  /// Whether letting go at [travel] px would count, where that is not the
  /// share [sideArmAt] of the way.
  bool Function(double travel)? armedAt;

  /// The thing this swipe moves; null leaves the touch alone.
  SurfaceGesture? Function() begin = _nothing;

  /// Px that are the whole way.
  double Function() width = _one;

  /// Whether a finger landing here may start a swipe.
  bool Function(Offset global)? allow;

  static SurfaceGesture? _nothing() => null;
  static double _one() => 1;

  int? _pointer;
  Offset _from = Offset.zero;
  Offset _at = Offset.zero;
  final _tracker = _Velocity();
  SurfaceGesture? _moving;
  bool _locked = false;
  bool _armed = false;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    if (_pointer != null || (allow?.call(event.position) ?? true) == false) return;
    startTrackingPointer(event.pointer, event.transform);
    _pointer = event.pointer;
    _from = _at = event.position;
    _tracker.reset(event.position, event.timeStamp);
    _locked = false;
    _armed = false;
  }

  @override
  void handleEvent(PointerEvent event) {
    if (event.pointer != _pointer) return;
    if (event is PointerMoveEvent) {
      _at = event.position;
      _tracker.add(event.position, event.timeStamp);
      if (!_locked) {
        switch (lockSwipe(_at - _from, dir: eitherWay ? (_at.dx < _from.dx ? -1 : 1) : dir)) {
          case SwipeAxis.undecided:
            return;
          case SwipeAxis.other:
            resolve(GestureDisposition.rejected);
            stopTrackingPointer(event.pointer);
            _pointer = null;
            return;
          case SwipeAxis.along:
            _locked = true;
            resolve(GestureDisposition.accepted);
        }
      }
      _move();
    } else if (event is PointerUpEvent) {
      _at = event.position;
      final velocity = _tracker.velocityAt(event.timeStamp) * dir;
      final moving = _locked ? (_moving ?? begin()) : null;
      if (moving != null) _moving = moving;
      final carried = moving == null ? 0.0 : _travel(moving);
      _end();
      if (moving == null) {
        resolve(GestureDisposition.rejected);
        return;
      }
      final share = carried / math.max(width(), 1);
      moving.settle(
        lands: surfaceLands(share: share, velocity: velocity),
        velocity: velocity,
      );
    } else if (event is PointerCancelEvent) {
      final moving = _moving;
      _end();
      moving?.cancel();
      resolve(GestureDisposition.rejected);
    }
  }

  double _travel(SurfaceGesture moving) => math.max(0, moving.carried + dir * (_at.dx - _from.dx));

  bool _arms(double travel) => armedAt?.call(travel) ?? travel >= sideArmAt * math.max(width(), 1);

  void _move() {
    final caught = _moving == null;
    final moving = _moving ??= begin();
    if (moving == null) {
      resolve(GestureDisposition.rejected);
      _end();
      return;
    }
    // Caught past the point: nothing was crossed.
    if (caught) _armed = _arms(moving.carried);
    final travel = _travel(moving);
    final armed = _arms(travel);
    if (armed && !_armed) unawaited(HapticFeedback.selectionClick());
    _armed = armed;
    moving.update(travel);
  }

  void _end() {
    final pointer = _pointer;
    if (pointer != null) stopTrackingPointer(pointer);
    _pointer = null;
    _moving = null;
    _locked = false;
  }

  @override
  void acceptGesture(int pointer) {
    if (_pointer == pointer && _locked) _move();
  }

  @override
  void rejectGesture(int pointer) {
    if (_pointer != pointer) return;
    final moving = _moving;
    _end();
    moving?.cancel();
  }

  @override
  void didStopTrackingLastPointer(int pointer) {}

  @override
  String get debugDescription => 'surface swipe';
}

/// The finger's speed along the screen's x axis over its last 100 ms, px/s.
class _Velocity {
  final _samples = <(Duration, double)>[];

  void reset(Offset at, Duration time) {
    _samples
      ..clear()
      ..add((time, at.dx));
  }

  void add(Offset at, Duration time) {
    _samples.add((time, at.dx));
    while (_samples.length > 1 && time - _samples.first.$1 > const Duration(milliseconds: 100)) {
      _samples.removeAt(0);
    }
  }

  /// Zero once the finger has rested for the whole window before letting go.
  double velocityAt(Duration now) {
    if (_samples.length < 2 || now - _samples.last.$1 > const Duration(milliseconds: 100)) return 0;
    final (t0, x0) = _samples.first;
    final (t1, x1) = _samples.last;
    final ms = (t1 - t0).inMicroseconds / 1000;
    return ms <= 0 ? 0 : (x1 - x0) / ms * 1000;
  }
}

/// Puts a [SurfaceSwipe] around [child]. A touch that is not this swipe goes
/// through to whatever is under it.
class SurfaceZone extends StatelessWidget {
  const SurfaceZone({
    required this.dir,
    required this.begin,
    required this.child,
    this.allow,
    super.key,
  });

  final int dir;
  final SurfaceGesture? Function() begin;
  final bool Function(Offset global)? allow;
  final Widget child;

  @override
  Widget build(BuildContext context) => RawGestureDetector(
    behavior: HitTestBehavior.translucent,
    gestures: <Type, GestureRecognizerFactory>{
      SurfaceSwipe: GestureRecognizerFactoryWithHandlers<SurfaceSwipe>(
        () => SurfaceSwipe(dir: dir),
        (swipe) => swipe
          ..begin = begin
          ..allow = allow
          ..width = (() => MediaQuery.sizeOf(context).width),
      ),
    },
    child: child,
  );
}

/// A horizontal scroller that keeps a swipe right while it can still scroll
/// back to its start (decision BU): a code block or a table.
class SwipeScroll extends StatefulWidget {
  const SwipeScroll({required this.child, this.padding, super.key});

  final Widget child;
  final EdgeInsetsGeometry? padding;

  @override
  State<SwipeScroll> createState() => _SwipeScrollState();
}

class _SwipeScrollState extends State<SwipeScroll> {
  final _controller = ScrollController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MetaData(
    metaData: _controller,
    behavior: HitTestBehavior.translucent,
    child: SingleChildScrollView(
      controller: _controller,
      scrollDirection: Axis.horizontal,
      padding: widget.padding,
      child: widget.child,
    ),
  );
}

/// Whether a [SwipeScroll] under [global] can still scroll toward its start,
/// which a swipe right must leave to it.
bool scrollsBack(Offset global, {required int viewId}) {
  final hit = HitTestResult();
  WidgetsBinding.instance.hitTestInView(hit, global, viewId);
  for (final entry in hit.path) {
    final target = entry.target;
    if (target is RenderMetaData && target.metaData is ScrollController) {
      final controller = target.metaData as ScrollController;
      if (controller.hasClients && controller.position.extentBefore > 0.5) return true;
    }
  }
  return false;
}

/// Where a level sits while a swipe moves it. The level's own swipe back asks
/// this.
abstract interface class SurfaceSeat {
  /// The finger takes it, in flight or at rest, to carry it back out.
  SurfaceGesture? swipeAway();
}

/// Hands the [SurfaceSeat] a level sits on to the level.
class SurfaceHandle extends InheritedWidget {
  const SurfaceHandle({required this.seat, required super.child, super.key});

  final SurfaceSeat seat;

  static SurfaceSeat? of(BuildContext context) => context.getInheritedWidgetOfExactType<SurfaceHandle>()?.seat;

  @override
  bool updateShouldNotify(SurfaceHandle old) => seat != old.seat;
}
