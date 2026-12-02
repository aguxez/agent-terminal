/// Home and a channel are one horizontal surface (Open Design decision BU): a
/// swipe carries one across the other 1:1 with the finger, lands past a tick
/// at 40% of the way or on a flick, and an early release returns on BB's
/// spring. This file holds the rule, the recognizer, the route that carries
/// the channel and the pieces that let a scroller keep its own swipe.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../design/layout.dart';
import '../design/pane.dart';
import '../design/tokens.dart';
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
/// A touch that goes any other way is left to scrolls and taps.
class SurfaceSwipe extends OneSequenceGestureRecognizer {
  SurfaceSwipe({required this.dir, super.debugOwner});

  final int dir;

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
        switch (lockSwipe(_at - _from, dir: dir)) {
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

  void _move() {
    final moving = _moving ??= begin();
    if (moving == null) {
      resolve(GestureDisposition.rejected);
      _end();
      return;
    }
    final travel = _travel(moving);
    final armed = travel >= sideArmAt * math.max(width(), 1);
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
    this.width,
    super.key,
  });

  final int dir;
  final SurfaceGesture? Function() begin;
  final bool Function(Offset global)? allow;

  /// Px that are the whole way; the window's, or the pane's where it docks.
  final double Function(BuildContext context)? width;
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
          ..width = (() => (width ?? surfaceWidth)(context)),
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

/// How much of the way Home has gone to the left while a channel comes in,
/// 0 to 1; Home reads it so both move with the finger.
final ValueNotifier<double> surfaceTravel = ValueNotifier<double>(0);

/// Home, carried left as the channel comes in from the right.
class SurfaceBeside extends StatelessWidget {
  const SurfaceBeside({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<double>(
    valueListenable: surfaceTravel,
    child: RepaintBoundary(child: child),
    // Always wrapped: a child that changes parent is rebuilt, and a finger's recognizer with it.
    builder: (context, travel, child) => FractionalTranslation(translation: Offset(-travel, 0), child: child),
  );
}

/// The px a swipe across the surface goes: the window, or the pane on an
/// expanded window, where the channel docks and Home stays.
double surfaceWidth(BuildContext context) {
  final size = MediaQuery.sizeOf(context);
  return atDocksBeside(size.width, size.height) ? atPaneWidth(size.width) : size.width;
}

/// Where a channel sits while the surface moves it: on a route, or in the
/// overlay while a finger brings it in from Home. The channel's own swipe back
/// asks this, so it does not care which.
abstract interface class SurfaceSeat {
  /// The finger takes it, in flight or at rest, to carry it back out.
  SurfaceGesture? swipeAway();
}

/// Hands the [SurfaceSeat] a channel sits on to the channel.
class SurfaceHandle extends InheritedWidget {
  const SurfaceHandle({required this.seat, required super.child, super.key});

  final SurfaceSeat seat;

  static SurfaceSeat? of(BuildContext context) => context.getInheritedWidgetOfExactType<SurfaceHandle>()?.seat;

  @override
  bool updateShouldNotify(SurfaceHandle old) => seat != old.seat;
}

/// What a seat shares: one controller from 0 (Home) to 1 (the channel) that a
/// finger and its spring drive.
mixin _Driven implements SurfaceSeat {
  AnimationController? get drive;

  /// Px of the whole move.
  double get width;

  /// Reduced motion: it lands at once, though a finger still moves it.
  bool get still;

  /// Counts the finger's grabs, so a spring a finger caught does not land.
  int epoch = 0;

  /// Closed under the finger, by a system back: whatever the finger does, it ends at Home.
  bool get gone => false;

  /// A finger took the seat.
  void held();

  /// The spring ended at [to]: 1 is the channel, 0 is Home.
  void arrived(double to);

  @override
  SurfaceGesture? swipeAway() => drive == null ? null : grab(entering: false);

  SurfaceGesture grab({required bool entering}) {
    final controller = drive!;
    epoch++;
    controller.stop();
    if (entering) controller.value = 0;
    held();
    return _Carry(this, entering: entering, from: controller.value, epoch: epoch);
  }
}

/// The route a channel is on. It comes in from the right and goes back out
/// the way it came; a swipe drives its controller 1:1, and a push or a pop
/// without a finger runs the same movement on the app's ease.
class SurfaceRoute extends PageRoute<void> with _Driven {
  SurfaceRoute({
    required this.page,
    required this.docked,
    required this.width,
    required this.still,
    this.instant = false,
    super.settings,
  });

  final WidgetBuilder page;

  /// An expanded window docks it as the right pane (decision BD); Home stays.
  final bool docked;

  @override
  final double width;

  @override
  final bool still;

  /// Already shown by the overlay that carried it in: it lands where it is.
  final bool instant;

  /// The navigator a finger holds this route on; the route has none left to ask by `dispose`.
  NavigatorState? _holder;

  @override
  AnimationController? get drive => controller;

  @override
  bool get gone => !isActive;

  @override
  void held() {
    if (_holder != null) {
      return;
    }
    _holder = navigator;
    _holder?.didStartUserGesture();
  }

  void _released() {
    _holder?.didStopUserGesture();
    _holder = null;
  }

  @override
  void arrived(double to) {
    _released();
    // A system back can pop this route under the finger; popping again would take Home.
    if (to != 0 || !isActive) {
      return;
    }
    if (isCurrent) {
      navigator?.pop();
    } else {
      navigator?.removeRoute(this);
    }
  }

  @override
  bool get opaque => !docked;

  @override
  bool get barrierDismissible => docked;

  @override
  Color? get barrierColor => null;

  @override
  String? get barrierLabel => docked ? 'Dismiss' : null;

  @override
  bool get maintainState => true;

  @override
  Duration get transitionDuration => still || instant ? Duration.zero : AtMotion.tEnter;

  @override
  Duration get reverseTransitionDuration => still ? Duration.zero : AtMotion.tExit;

  @override
  void install() {
    super.install();
    controller?.addListener(_publish);
    if (docked) {
      atPaneDocked.value = true;
    }
  }

  @override
  TickerFuture didPush() {
    final pushed = super.didPush();
    if (still || instant) {
      return pushed;
    }
    return controller!.animateTo(1, curve: AtMotion.easeOut);
  }

  @override
  bool didPop(void result) {
    final popped = super.didPop(result);
    if (docked) {
      atPaneDocked.value = false;
    }
    if (!still && _holder == null && controller != null && controller!.value > 0) {
      // animateBack eases over elapsed time, so it takes the curve unflipped.
      unawaited(controller!.animateBack(0, curve: AtMotion.easeOut));
    }
    return popped;
  }

  void _publish() => publishTravel(controller!.value, docked: docked);

  @override
  void dispose() {
    controller?.removeListener(_publish);
    _released();
    if (docked) {
      atPaneDocked.value = false;
    }
    scheduleMicrotask(() => surfaceTravel.value = 0);
    super.dispose();
  }

  @override
  Widget buildPage(BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation) =>
      SurfaceHandle(
        seat: this,
        child: seated(context, page, animation, docked: docked, width: width),
      );
}

/// Home carries left with the channel, unless the channel docks beside it.
void publishTravel(double value, {required bool docked}) {
  final travel = docked ? 0.0 : value;
  if (surfaceTravel.value != travel) {
    surfaceTravel.value = travel;
  }
}

/// A page where a seat puts it: in from the right as [animation] goes 0 to 1,
/// on the window's width, or on a docked pane's own width and edge.
Widget seated(
  BuildContext context,
  WidgetBuilder page,
  Animation<double> animation, {
  required bool docked,
  required double width,
}) {
  Widget slide(Widget child) => AnimatedBuilder(
    animation: animation,
    child: RepaintBoundary(child: child),
    builder: (context, child) => FractionalTranslation(translation: Offset(1 - animation.value, 0), child: child),
  );
  if (!docked) {
    return slide(Builder(builder: page));
  }
  final view = MediaQuery.of(context);
  return Align(
    alignment: Alignment.centerRight,
    child: SizedBox(
      width: width,
      height: view.size.height,
      child: slide(
        MediaQuery(
          data: view.copyWith(size: Size(width, view.size.height)),
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: Border(left: BorderSide(color: AtColors.line)),
            ),
            child: Builder(builder: page),
          ),
        ),
      ),
    ),
  );
}

/// A swipe left on Home brings its channel in from the overlay, because a
/// route cannot be pushed under a finger: the navigator cancels every touch
/// when it is. Letting go lands the channel on its route, in the frame the
/// overlay leaves, and an early release takes the overlay away again.
class SurfacePeek with _Driven {
  SurfacePeek._(this._navigator, this._route, this._onGone) {
    _controller = AnimationController(vsync: _navigator.overlay!, value: 0);
    _controller.addListener(() => publishTravel(_controller.value, docked: _route.docked));
    _entry = OverlayEntry(
      builder: (context) => SurfaceHandle(
        seat: this,
        child: seated(context, _route.page, _controller, docked: _route.docked, width: _route.width),
      ),
    );
  }

  /// Puts [route]'s page in the overlay and hands the finger its way in.
  /// [onGone] runs if the swipe is let go early and the channel never lands.
  static SurfaceGesture enter(NavigatorState navigator, SurfaceRoute route, {required VoidCallback onGone}) {
    final peek = SurfacePeek._(navigator, route, onGone);
    navigator.overlay!.insert(peek._entry);
    if (route.docked) {
      atPaneDocked.value = true;
    }
    return peek.grab(entering: true);
  }

  final NavigatorState _navigator;
  final SurfaceRoute _route;
  final VoidCallback _onGone;
  late final AnimationController _controller;
  late final OverlayEntry _entry;

  @override
  AnimationController? get drive => _controller;

  @override
  double get width => _route.width;

  @override
  bool get still => _route.still;

  @override
  void held() {}

  @override
  void arrived(double to) {
    if (to == 1) {
      _land();
    } else {
      _leave();
    }
  }

  /// The channel is the route now, in the frame the overlay goes.
  void _land() {
    final route = SurfaceRoute(
      settings: _route.settings,
      page: _route.page,
      docked: _route.docked,
      width: _route.width,
      still: _route.still,
      instant: true,
    );
    unawaited(_navigator.push(route));
    _discard();
    unawaited(route.popped.then((_) => _onGone()));
  }

  void _leave() {
    _discard();
    if (_route.docked) {
      atPaneDocked.value = false;
    }
    surfaceTravel.value = 0;
    _onGone();
  }

  /// The overlay's entry and controller outlive the frame that unmounts them.
  void _discard() {
    _entry.remove();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _entry.dispose();
      _controller.dispose();
    });
  }
}

/// The finger's hold on a seat: [entering] a channel from Home, or carrying
/// it back out.
final class _Carry implements SurfaceGesture {
  _Carry(this._seat, {required this.entering, required double from, required this.epoch})
    : carried = entering ? 0 : (1 - from) * _seat.width;

  final _Driven _seat;
  final bool entering;
  final int epoch;

  @override
  final double carried;

  AnimationController? get _controller => _seat.epoch == epoch ? _seat.drive : null;

  @override
  void update(double travel) {
    final controller = _controller;
    if (controller == null) {
      return;
    }
    final share = (travel / math.max(_seat.width, 1)).clamp(0.0, 1.0);
    controller.value = entering ? share : 1 - share;
  }

  @override
  void settle({required bool lands, required double velocity}) {
    final controller = _controller;
    if (controller == null) {
      return;
    }
    final to = !_seat.gone && entering == lands ? 1.0 : 0.0;
    final speed = velocity / math.max(_seat.width, 1) * (entering ? 1 : -1);
    if (_seat.still || (controller.value - to).abs() < 0.001) {
      _land(controller, to);
      return;
    }
    unawaited(
      controller
          .animateWith(SpringSimulation(sideSpring, controller.value, to, speed))
          .then((_) => _land(controller, to), onError: (_) {}),
    );
  }

  @override
  void cancel() => settle(lands: false, velocity: 0);

  void _land(AnimationController controller, double to) {
    if (_seat.epoch != epoch) {
      return;
    }
    controller.value = to;
    _seat.arrived(to);
  }
}

/// The one-time nudge (decision BU): the row slides 28px left in 180 ms on
/// `--ease-out` and springs back on BB's spring, once, with no words. Reduced
/// motion shows none and does not count it.
class RowNudge extends StatefulWidget {
  const RowNudge({required this.child, this.onNudged, super.key});

  final Widget child;

  /// Called once the slide has ended, not as it starts: the app remembers it
  /// and stops building this widget, which would cut the slide off.
  final VoidCallback? onNudged;

  @override
  State<RowNudge> createState() => _RowNudgeState();
}

class _RowNudgeState extends State<RowNudge> with SingleTickerProviderStateMixin {
  static const _by = 28.0;
  static const _wait = Duration(milliseconds: 600);

  late final _slide = AnimationController.unbounded(vsync: this);
  Timer? _timer;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_timer != null || MediaQuery.disableAnimationsOf(context)) return;
    _timer = Timer(_wait, _run);
  }

  Future<void> _run() async {
    if (!mounted) return;
    await _slide.animateTo(_by, duration: const Duration(milliseconds: 180), curve: AtMotion.easeOut);
    if (!mounted) return;
    await _slide.animateWith(SpringSimulation(sideSpring, _by, 0, 0));
    if (mounted) widget.onNudged?.call();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _slide.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _slide,
    child: widget.child,
    builder: (context, child) => Transform.translate(offset: Offset(-_slide.value, 0), child: child),
  );
}
