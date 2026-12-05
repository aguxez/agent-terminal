/// The group model's levels (decision CH): a workspace and a goal come in from
/// 16px right in `--t-flip`; a swipe right anywhere in the view is Back, 1:1
/// with the finger and fading with the distance, landing at 40% of the width or
/// on a flick; leaving without a finger brings the level underneath in from
/// 16px left. A move made from the keyboard lands at once.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../design/tokens.dart';
import 'page_turn.dart';
import 'surface.dart';

const _shift = 16.0;

final _pressKeys = {
  LogicalKeyboardKey.enter,
  LogicalKeyboardKey.numpadEnter,
  LogicalKeyboardKey.space,
  LogicalKeyboardKey.select,
  LogicalKeyboardKey.escape,
};

/// Whether the move being made now came from a keyboard.
bool keyboardMove() => HardwareKeyboard.instance.logicalKeysPressed.any(_pressKeys.contains);

/// The level a Back without a finger uncovered last; counted so each one plays.
final _uncovered = ValueNotifier<({Route<Object?> route, int turn})?>(null);

/// A level another can sit on: it comes back in from the left when that one
/// leaves without a finger.
class LevelUnder extends StatefulWidget {
  const LevelUnder({required this.child, super.key});

  final Widget child;

  @override
  State<LevelUnder> createState() => _LevelUnderState();
}

class _LevelUnderState extends State<LevelUnder> {
  int _turn = 0;

  @override
  void initState() {
    super.initState();
    _uncovered.addListener(_check);
  }

  @override
  void dispose() {
    _uncovered.removeListener(_check);
    super.dispose();
  }

  void _check() {
    final last = _uncovered.value;
    if (last != null && last.route == ModalRoute.of(context)) setState(() => _turn = last.turn);
  }

  @override
  Widget build(BuildContext context) => PageTurn(turn: _turn, from: -_shift, playOnMount: false, child: widget.child);
}

class LevelRoute extends PageRoute<void> implements SurfaceSeat {
  LevelRoute({required this.page, required this.still, this.instant = false, super.settings});

  final WidgetBuilder page;

  /// Reduced motion: nothing moves on its own, though a finger still does.
  final bool still;

  /// Opened from the keyboard.
  final bool instant;

  /// A finger, or the move it let go of, has the level: it goes across the
  /// whole width rather than the entrance's 16px.
  bool _held = false;
  int _grabs = 0;
  Route<Object?>? _under;
  NavigatorState? _gesture;

  static int _turns = 0;

  @override
  bool get opaque => true;

  @override
  Color? get barrierColor => null;

  @override
  String? get barrierLabel => null;

  @override
  bool get maintainState => true;

  @override
  Duration get transitionDuration => still || instant ? Duration.zero : AtMotion.tFlip;

  @override
  Duration get reverseTransitionDuration => Duration.zero;

  @override
  void didChangePrevious(Route<Object?>? previousRoute) {
    _under = previousRoute;
    super.didChangePrevious(previousRoute);
  }

  @override
  bool didPop(void result) {
    final byFinger = _held;
    final under = _under;
    final popped = super.didPop(result);
    if (popped && !byFinger && !still && !keyboardMove() && under != null) {
      _uncovered.value = (route: under, turn: ++_turns);
    }
    return popped;
  }

  @override
  SurfaceGesture? swipeAway() {
    final drive = controller;
    if (drive == null || !isActive) return null;
    // Still coming in, it is drawn along the entrance's 16px; a finger takes it
    // from there, now measured across the width.
    final carried = _held ? 1 - drive.value : _shift * (1 - AtMotion.easeOut.transform(drive.value)) / _LevelCarry._width(this);
    drive.stop();
    _held = true;
    drive.value = 1 - carried;
    if (_gesture == null) {
      _gesture = navigator;
      _gesture?.didStartUserGesture();
    }
    return _LevelCarry(this, ++_grabs, carried);
  }

  /// The controller while [grab] is the finger's latest hold on this level.
  AnimationController? _heldBy(int grab) => grab == _grabs && isActive ? controller : null;

  void _rest({required bool left}) {
    _gesture?.didStopUserGesture();
    _gesture = null;
    if (!left) {
      _held = false;
      changedInternalState();
    } else if (isCurrent) {
      navigator?.pop();
    } else if (isActive) {
      navigator?.removeRoute(this);
    }
  }

  @override
  void dispose() {
    _gesture?.didStopUserGesture();
    _gesture = null;
    super.dispose();
  }

  @override
  Widget buildPage(BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation) =>
      SurfaceHandle(seat: this, child: LevelUnder(child: Builder(builder: page)));

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) =>
      AnimatedBuilder(
        animation: animation,
        child: RepaintBoundary(child: child),
        builder: (context, child) {
          final at = _held ? animation.value : AtMotion.easeOut.transform(animation.value);
          final across = _held ? MediaQuery.sizeOf(context).width : _shift;
          return Opacity(
            opacity: at.clamp(0.0, 1.0),
            child: Transform.translate(offset: Offset(across * (1 - at), 0), child: child),
          );
        },
      );
}

class _LevelCarry implements SurfaceGesture {
  _LevelCarry(this._route, this._grab, double share) : carried = share * _width(_route);

  final LevelRoute _route;
  final int _grab;

  @override
  final double carried;

  static double _width(LevelRoute route) {
    final context = route.navigator?.context;
    return context == null ? 1 : math.max(MediaQuery.sizeOf(context).width, 1);
  }

  AnimationController? get _drive => _route._heldBy(_grab);

  @override
  void update(double travel) => _drive?.value = 1 - (travel / _width(_route)).clamp(0.0, 1.0);

  @override
  void settle({required bool lands, required double velocity}) {
    final drive = _drive;
    if (drive == null) return;
    final to = lands ? 0.0 : 1.0;
    if (_route.still || (drive.value - to).abs() < 0.001) {
      drive.value = to;
      _route._rest(left: lands);
      return;
    }
    unawaited(
      drive.animateTo(to, duration: AtMotion.tFlip, curve: AtMotion.easeOut).then((_) {
        if (_grab == _route._grabs) _route._rest(left: lands);
      }),
    );
  }

  @override
  void cancel() => settle(lands: false, velocity: 0);
}
