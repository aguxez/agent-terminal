/// On an expanded window the canvas is the left pane and the goal opened from
/// it docks on the right (decision BD). The pane comes in from the right edge,
/// follows a swipe right 1:1, and leaves the way it came; the canvas stays
/// live beside it. A window that stops docking gives the goal the whole width.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

import '../../design/layout.dart';
import '../../design/pane.dart';
import '../../design/tokens.dart';
import '../surface.dart';
import 'canvas_controller.dart' show canvasSpring;

/// What the canvas holds over itself that Back closes before the pane: every
/// [PopScope] of a route hears the same Back.
class BesideBack {
  bool canvasFirst = false;

  /// The docked goal holds its head unfolded.
  bool goalFirst = false;

  static BesideBack? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_BesideScope>()?.back;
}

class _BesideScope extends InheritedWidget {
  const _BesideScope({required this.back, required super.child});

  final BesideBack back;

  @override
  bool updateShouldNotify(_BesideScope old) => false;
}

class GoalBeside extends StatefulWidget {
  const GoalBeside({required this.canvas, required this.onClose, this.goal, super.key});

  final Widget canvas;

  /// The open goal's view, keyed by its goal; null closes the pane.
  final Widget? goal;
  final VoidCallback onClose;

  @override
  State<GoalBeside> createState() => _GoalBesideState();
}

class _GoalBesideState extends State<GoalBeside> with SingleTickerProviderStateMixin implements SurfaceSeat {
  /// How far right of its place the pane is drawn, in px.
  late final _x = AnimationController.unbounded(vsync: this);

  /// What the pane holds, kept while it leaves.
  Widget? _shown;
  double _width = 0;
  double _taken = 0;
  int _leaving = 0;

  /// The spring of the swipe that is closing the pane, started as the finger
  /// let go rather than a rebuild later.
  TickerFuture? _thrown;
  ModalRoute<Object?>? _route;
  final _back = BesideBack();

  /// Nothing, while another page covers this one.
  double _lane() => (_route?.secondaryAnimation?.isDismissed ?? true) ? _taken : 0;

  @override
  void initState() {
    super.initState();
    atGoalLanes.add(_lane);
  }

  bool get _still => MediaQuery.disableAnimationsOf(context);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
    _shown ??= widget.goal;
  }

  @override
  void didUpdateWidget(GoalBeside old) {
    super.didUpdateWidget(old);
    if (widget.goal case final goal?) {
      final opening = old.goal == null;
      _shown = goal;
      if (!opening) return;
      _leaving++;
      if (_still) {
        _x.value = 0;
        return;
      }
      if (!_x.isAnimating && _x.value == 0) _x.value = _paneWidth(MediaQuery.sizeOf(context));
      unawaited(_x.animateTo(0, duration: AtMotion.tEnter, curve: AtMotion.easeOut));
    } else if (old.goal != null) {
      _leave();
    }
  }

  void _leave() {
    final turn = ++_leaving;
    void gone() {
      if (!mounted || turn != _leaving) return;
      setState(() => _shown = null);
      _x.value = 0;
    }

    final thrown = _thrown;
    _thrown = null;
    if (_still) {
      gone();
      return;
    }
    final out = thrown ?? _x.animateTo(_width, duration: AtMotion.tExit, curve: AtMotion.easeOut);
    unawaited(out.then((_) => gone()));
  }

  void _throw(double velocity) {
    if (_still) return;
    _thrown = _x.animateWith(SpringSimulation(
      canvasSpring,
      _x.value,
      _width,
      velocity,
      tolerance: const Tolerance(distance: 0.5, velocity: 5),
      snapToEnd: true,
    ));
  }

  @override
  SurfaceGesture? swipeAway() => widget.goal == null ? null : _PaneCarry(this, math.max(0, _x.value));

  static double _paneWidth(Size window) =>
      atDocksBeside(window.width, window.height) ? atPaneWidth(window.width) : window.width;

  @override
  void dispose() {
    atGoalLanes.remove(_lane);
    _x.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final window = MediaQuery.of(context);
    final size = window.size;
    final docks = atDocksBeside(size.width, size.height);
    _width = _paneWidth(size);
    final open = widget.goal != null;
    final taken = _taken = open && docks ? _width : 0.0;
    final shown = _shown;
    return PopScope(
      canPop: !open,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !_back.canvasFirst && !_back.goalFirst) widget.onClose();
      },
      child: Stack(
        children: [
          Positioned(
            left: 0,
            top: 0,
            bottom: 0,
            right: taken,
            child: Offstage(
              offstage: open && !docks,
              child: MediaQuery(
                data: window.copyWith(size: Size(size.width - taken, size.height)),
                child: _BesideScope(back: _back, child: AtOwnColumn(own: taken > 0, child: widget.canvas)),
              ),
            ),
          ),
          if (shown != null)
            Positioned(
              top: 0,
              bottom: 0,
              right: 0,
              width: _width,
              // A frame of a drag moves this layer and leaves the canvas painted.
              child: RepaintBoundary(child: AnimatedBuilder(
                animation: _x,
                builder: (_, pane) => Transform.translate(offset: Offset(_x.value, 0), child: pane),
                child: MediaQuery(
                  data: window.copyWith(size: Size(_width, size.height)),
                  child: DecoratedBox(
                    position: DecorationPosition.foreground,
                    decoration: BoxDecoration(border: Border(left: BorderSide(color: AtColors.line))),
                    child: SurfaceHandle(seat: this, child: _BesideScope(back: _back, child: RepaintBoundary(child: shown))),
                  ),
                ),
              )),
            ),
        ],
      ),
    );
  }
}

/// A finger carrying the pane out.
class _PaneCarry implements SurfaceGesture {
  _PaneCarry(this.pane, this.carried) {
    pane._x.stop();
    pane._thrown = null;
  }

  final _GoalBesideState pane;

  @override
  final double carried;

  @override
  void update(double travel) => pane._x.value = travel;

  @override
  void settle({required bool lands, required double velocity}) {
    if (lands) {
      pane._throw(velocity);
      pane.widget.onClose();
    } else {
      _back(velocity);
    }
  }

  @override
  void cancel() => _back(0);

  void _back(double velocity) {
    if (pane._still) {
      pane._x.value = 0;
      return;
    }
    unawaited(pane._x.animateWith(SpringSimulation(canvasSpring, pane._x.value, 0, velocity, snapToEnd: true)));
  }
}
