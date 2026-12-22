/// The bottom dock of the canvas (goal #8283): a panel over the canvas's lower
/// part, with no scrim, so the camera can be seen going to what the card is
/// about. It comes up on the sheet's motion and a finger carries it back down:
/// 1:1 while held, then a spring from the speed it was let go at. A finger
/// catches it wherever it is.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

import '../../design/glass.dart';
import '../../design/tokens.dart';
import 'canvas_controller.dart' show canvasSpring;

/// A release faster than this goes the way it was thrown, px/s.
const _flick = 500.0;

/// The share of its height past which a slow release lets go of it.
const _past = 0.4;

/// What of an upward pull the panel follows: it has nowhere further to go.
const _give = 0.2;

/// The most of its room the panel takes.
const dockShare = 0.85;

class DockPanel extends StatefulWidget {
  const DockPanel({required this.child, required this.onDismiss, this.label = 'Dock', super.key});

  /// Null while the dock is shut.
  final Widget? child;

  /// A finger carried it away, and it has gone.
  final VoidCallback onDismiss;
  final String label;

  @override
  State<DockPanel> createState() => _DockPanelState();
}

class _DockPanelState extends State<DockPanel> with SingleTickerProviderStateMixin {
  /// How much of its height is below the edge: 0 up, 1 gone. Under 0 while
  /// pulled past its place.
  late final _below = AnimationController.unbounded(vsync: this, value: 1)..addStatusListener(_settled);
  final _panel = GlobalKey();

  /// What it holds, kept while it leaves.
  Widget? _shown;

  /// Where the finger has pulled it, before the give at the top.
  double _pulled = 0;
  bool _held = false;

  /// A finger's throw is taking it away.
  bool _thrown = false;

  bool get _still => MediaQuery.disableAnimationsOf(context);

  double get _height => math.max(1, (_panel.currentContext?.findRenderObject() as RenderBox?)?.size.height ?? 1);

  @override
  void initState() {
    super.initState();
    _shown = widget.child;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_shown != null && _below.value == 1 && !_below.isAnimating) _come();
  }

  @override
  void didUpdateWidget(DockPanel old) {
    super.didUpdateWidget(old);
    final child = widget.child;
    if (child != null) {
      final opening = old.child == null;
      _shown = child;
      if (opening) {
        _thrown = false;
        _come();
      }
    } else if (old.child != null) {
      _go();
    }
  }

  void _come() {
    if (_held) return;
    if (_still) {
      _below.value = 0;
    } else {
      unawaited(_below.animateTo(0, duration: AtMotion.tEnter, curve: AtMotion.easeOut));
    }
  }

  void _go() {
    if (_thrown || _held) return;
    if (_still) {
      _below.value = 1;
      _gone();
    } else {
      unawaited(_below.animateTo(1, duration: AtMotion.tExit, curve: AtMotion.easeDrawer).then((_) => _gone()));
    }
  }

  void _gone() {
    if (mounted && widget.child == null && _below.value >= 1) setState(() => _shown = null);
  }

  void _settled(AnimationStatus status) {
    if (!status.isCompleted || !_thrown || _below.value < 1 - 0.01) return;
    _thrown = false;
    widget.onDismiss();
    // An owner that keeps it open gets it back.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.child != null && !_held && !_below.isAnimating && _below.value > 0) _come();
    });
  }

  void _start(DragStartDetails details) {
    _held = true;
    _thrown = false;
    _below.stop();
    final at = _below.value;
    _pulled = at < 0 ? at / _give : at;
  }

  void _drag(DragUpdateDetails details) {
    _pulled += details.delta.dy / _height;
    _below.value = _pulled < 0 ? _pulled * _give : _pulled;
  }

  void _end(DragEndDetails details) {
    _held = false;
    final speed = details.velocity.pixelsPerSecond.dy;
    final away = speed > _flick || (_below.value > _past && speed > -_flick);
    _release(away: away, velocity: speed / _height);
  }

  void _cancel() {
    if (!_held) return;
    _held = false;
    _release(away: false, velocity: 0);
  }

  void _release({required bool away, required double velocity}) {
    // It was shut while the finger held it.
    final target = away || widget.child == null ? 1.0 : 0.0;
    _thrown = target == 1 && widget.child != null;
    if (_still) {
      _below.value = target;
      if (target == 1) {
        if (_thrown) {
          _settled(AnimationStatus.completed);
        } else {
          _gone();
        }
      }
      return;
    }
    final spring = SpringSimulation(
      canvasSpring,
      _below.value,
      target,
      velocity,
      tolerance: const Tolerance(distance: 0.002, velocity: 0.02),
      snapToEnd: true,
    );
    unawaited(_below.animateWith(spring).then((_) {
      if (!mounted) return;
      if (_thrown) {
        _settled(AnimationStatus.completed);
      } else if (target == 1) {
        _gone();
      }
    }));
  }

  @override
  void dispose() {
    _below.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shown = _shown;
    if (shown == null) return const SizedBox.shrink();
    return LayoutBuilder(
      builder: (context, constraints) => Align(
        alignment: Alignment.bottomCenter,
        child: AnimatedBuilder(
          animation: _below,
          builder: (context, panel) => FractionalTranslation(translation: Offset(0, _below.value), child: panel),
          child: Semantics(
            container: true,
            explicitChildNodes: true,
            label: widget.label,
            onDismiss: widget.onDismiss,
            child: IgnorePointer(
              ignoring: widget.child == null && !_held,
              child: RawGestureDetector(
                behavior: HitTestBehavior.opaque,
                excludeFromSemantics: true,
                gestures: <Type, GestureRecognizerFactory>{
                  VerticalDragGestureRecognizer:
                      GestureRecognizerFactoryWithHandlers<VerticalDragGestureRecognizer>(
                    VerticalDragGestureRecognizer.new,
                    (drag) => drag
                      ..onStart = _start
                      ..onUpdate = _drag
                      ..onEnd = _end
                      ..onCancel = _cancel,
                  ),
                },
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                  child: ConstrainedBox(
                    key: _panel,
                    constraints: BoxConstraints(maxHeight: constraints.maxHeight * dockShare),
                    child: AtM3eSurface(
                      borderRadius: AtGlassRadii.sheet,
                      child: SizedBox(width: double.infinity, child: shown),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The bar you pull the dock by.
class DockGrab extends StatelessWidget {
  const DockGrab({super.key});

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
        child: SizedBox(
          height: AtSpace.space5,
          child: Center(
            child: Container(
              width: 32,
              height: 3,
              decoration: BoxDecoration(
                color: AtColors.line,
                borderRadius: BorderRadius.circular(AtGlassRadii.pill),
              ),
            ),
          ),
        ),
      );
}
