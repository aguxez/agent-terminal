/// The desk's right pane (decision CQ): its head and seam, how it comes and
/// goes, and the drags that resize it or push it out to the right.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/widgets.dart';

import '../../design/style.dart';
import '../../design/tokens.dart';
import 'desk_physics.dart';
import 'desk_rail.dart';

enum _Drag { seam, head }

class DeskPaneContainer extends StatefulWidget {
  const DeskPaneContainer({
    required this.open,
    required this.byPointer,
    required this.width,
    required this.maxWidth,
    required this.focus,
    required this.accentPrefix,
    required this.rest,
    required this.onWidthChanged,
    required this.onResetWidth,
    required this.onToggleFocus,
    required this.onClose,
    required this.onClosed,
    required this.child,
    this.onWidthCommitted,
    this.wrapTip,
    super.key,
  });

  final bool open;

  /// Whether a pointer made the last change of [open]; only then does it move.
  final bool byPointer;
  final double width;
  final double maxWidth;

  /// Full width: the pane takes what it is given and has no seam.
  final bool focus;

  /// The breadcrumb, `<accentPrefix> › <rest>`.
  final String accentPrefix;
  final String rest;

  final ValueChanged<double> onWidthChanged;
  final ValueChanged<double>? onWidthCommitted;
  final VoidCallback onResetWidth;
  final VoidCallback onToggleFocus;

  /// The close button.
  final void Function({required bool pointer}) onClose;

  /// A drag has taken the pane all the way out.
  final VoidCallback onClosed;
  final Widget child;
  final DeskTipWrap? wrapTip;

  @override
  State<DeskPaneContainer> createState() => _DeskPaneContainerState();
}

class _DeskPaneContainerState extends State<DeskPaneContainer> with TickerProviderStateMixin {
  late final AnimationController _presence = AnimationController(
    vsync: this,
    duration: AtMotion.tEnter,
    reverseDuration: AtMotion.tExit,
    value: widget.open ? 1 : 0,
    animationBehavior: AnimationBehavior.preserve,
  )..addStatusListener((status) {
      if (status == AnimationStatus.dismissed) setState(() => _leaving = null);
    });
  late final CurvedAnimation _shown =
      CurvedAnimation(parent: _presence, curve: AtMotion.easeOut, reverseCurve: AtMotion.reverseEaseOut);
  late final AnimationController _spring = AnimationController.unbounded(
    vsync: this,
    animationBehavior: AnimationBehavior.preserve,
  )..addListener(() => _offset.value = _spring.value);

  /// How far right of its place the pane is; negative while it resists
  /// widening.
  final ValueNotifier<double> _offset = ValueNotifier(0);

  /// What was shown, kept while it leaves.
  DeskPaneContainer? _leaving;

  final _close = GlobalKey();
  final _full = GlobalKey();
  final _body = GlobalKey();

  _Drag? _drag;
  int? _pointer;
  Offset _from = Offset.zero;
  double _fromWidth = 0;
  double _fromOffset = 0;
  bool _deciding = false;
  bool _caught = false;
  var _velocity = DeskVelocity();

  /// A trackpad swipe, as pan-zoom events or as scroll events.
  Offset _pan = Offset.zero;
  bool _panning = false;
  bool _panRefused = false;
  double? _wheel;
  Timer? _wheelEnd;

  @override
  void didUpdateWidget(DeskPaneContainer old) {
    super.didUpdateWidget(old);
    if (widget.open == old.open) return;
    if (widget.open) {
      final wasGone = _leaving == null;
      _leaving = null;
      _stop();
      _offset.value = 0;
      // Caught on its way out it is simply back.
      if (wasGone && widget.byPointer) {
        _presence.forward(from: 0);
      } else {
        _presence.value = 1;
      }
      return;
    }
    _endGesture();
    if (widget.byPointer) {
      _leaving = old;
      _presence.reverse();
    } else {
      _leaving = null;
      _presence.value = 0;
    }
  }

  @override
  void dispose() {
    _wheelEnd?.cancel();
    _shown.dispose();
    _presence.dispose();
    _spring.dispose();
    _offset.dispose();
    super.dispose();
  }

  void _stop() => _spring.stop();

  void _endGesture() {
    _stop();
    _wheelEnd?.cancel();
    _wheel = null;
    _drag = null;
    _pointer = null;
    _panning = false;
  }

  double get _width => widget.focus ? context.size?.width ?? widget.width : widget.width;

  void _release(double velocity) {
    final width = _width;
    final from = _offset.value;
    final out = deskPaneDismisses(offset: from, width: width, velocity: velocity);
    final to = out ? width : 0.0;
    void landed() {
      if (!out) {
        _offset.value = 0;
        return;
      }
      widget.onClosed();
      _offset.value = 0;
    }

    if (MediaQuery.disableAnimationsOf(context)) {
      landed();
      return;
    }
    _spring.value = from;
    _spring
        .animateWith(SpringSimulation(deskSpring, from, to, out ? math.max(velocity, 0) : velocity,
            tolerance: deskTolerance))
        .then((_) => landed());
  }

  bool _within(GlobalKey key, Offset position) {
    final box = key.currentContext?.findRenderObject();
    return box is RenderBox && (box.localToGlobal(Offset.zero) & box.size).contains(position);
  }

  void _down(_Drag drag, PointerDownEvent event) {
    if (_pointer != null || event.buttons != kPrimaryButton) return;
    if (drag == _Drag.head && (_within(_close, event.position) || _within(_full, event.position))) return;
    _caught = _spring.isAnimating;
    _stop();
    _drag = drag;
    _pointer = event.pointer;
    _from = event.position;
    _fromWidth = widget.width;
    _fromOffset = drag == _Drag.seam ? math.max(0, _offset.value) : _offset.value;
    _deciding = drag == _Drag.head;
    _velocity = DeskVelocity()..add(event.timeStamp, event.position.dx);
    if (drag == _Drag.seam) setState(() {});
  }

  void _move(PointerMoveEvent event) {
    if (event.pointer != _pointer) return;
    final delta = event.position - _from;
    if (_deciding) {
      if (delta.distance < 8) return;
      if (delta.dy.abs() > delta.dx.abs()) {
        _up(event);
        return;
      }
      _deciding = false;
    }
    _velocity.add(event.timeStamp, event.position.dx);
    if (_drag == _Drag.head) {
      _follow(_fromOffset + delta.dx);
      return;
    }
    final want = _fromWidth - _fromOffset - delta.dx;
    final max = math.max(deskPaneMin, widget.maxWidth);
    final width = want.clamp(deskPaneMin, max);
    if (width != widget.width) widget.onWidthChanged(width);
    // Past the widest and the narrowest the pane moves; nothing relayouts.
    _offset.value = want > max
        ? -deskRubber(want - max, 160)
        : want < deskPaneMin
            ? deskPaneMin - want
            : 0;
  }

  void _up(PointerEvent event) {
    if (event.pointer != _pointer) return;
    final drag = _drag;
    final velocity = _deciding ? 0.0 : _velocity.at(event.timeStamp);
    final moved = !_deciding;
    _pointer = null;
    _drag = null;
    _deciding = false;
    if (drag == _Drag.seam) {
      setState(() {});
      widget.onWidthCommitted?.call(widget.width);
      if (_offset.value != 0 || _caught) _release(velocity);
    } else if (moved || _caught || _offset.value != 0) {
      _release(velocity);
    }
  }

  void _follow(double offset) => _offset.value = offset >= 0 ? offset : -deskRubber(-offset, 120);

  /// Content that scrolls sideways keeps a sideways swipe.
  bool _scrollsSideways(Offset position) {
    var found = false;
    void visit(Element element) {
      if (found) return;
      if (element is StatefulElement && element.state is ScrollableState) {
        final state = element.state as ScrollableState;
        final box = element.findRenderObject();
        found = axisDirectionToAxis(state.axisDirection) == Axis.horizontal &&
            state.position.hasContentDimensions &&
            state.position.maxScrollExtent > 0 &&
            box is RenderBox &&
            (box.localToGlobal(Offset.zero) & box.size).contains(position);
      }
      if (!found) element.visitChildren(visit);
    }

    _body.currentContext?.visitChildElements(visit);
    return found;
  }

  bool get _swipes => widget.open && !widget.focus && _pointer == null;

  void _panStart(PointerPanZoomStartEvent event) {
    _pan = Offset.zero;
    _panning = false;
    _panRefused = !_swipes || _scrollsSideways(event.position);
  }

  void _panUpdate(PointerPanZoomUpdateEvent event) {
    if (_panRefused) return;
    _pan += event.panDelta;
    if (!_panning) {
      if (_pan.distance < 2) return;
      if (_pan.dx.abs() < _pan.dy.abs() * 1.5) {
        _panRefused = true;
        return;
      }
      _panning = true;
      _stop();
      _fromOffset = _offset.value;
      _velocity = DeskVelocity()..add(event.timeStamp, _fromOffset);
    }
    final at = _fromOffset + _pan.dx;
    _velocity.add(event.timeStamp, at);
    _follow(at);
  }

  void _panEnd(PointerPanZoomEndEvent event) {
    if (!_panning) return;
    _panning = false;
    _release(_velocity.at(event.timeStamp));
  }

  void _signal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !_swipes) return;
    final delta = event.scrollDelta;
    var at = _wheel;
    if (at == null) {
      if (_spring.isAnimating && _spring.value > 0 && delta.dx > 0) return;
      if (delta.dx.abs() < 2 || delta.dx.abs() < delta.dy.abs() * 1.5 || _scrollsSideways(event.position)) return;
      _stop();
      at = _offset.value;
      _velocity = DeskVelocity()..add(event.timeStamp, at);
    }
    at -= delta.dx;
    _wheel = at;
    _velocity.add(event.timeStamp, at);
    _follow(at);
    _wheelEnd?.cancel();
    // Far enough: go now rather than wait out the momentum.
    if (at > _width * 0.5) {
      _wheel = null;
      _release(math.max(_velocity.at(event.timeStamp), 500));
      return;
    }
    final last = event.timeStamp;
    _wheelEnd = Timer(const Duration(milliseconds: 120), () {
      _wheel = null;
      _release(_velocity.at(last));
    });
  }

  Widget _tip(Widget child, {String? tip, String? keys}) =>
      widget.wrapTip?.call(child, tip: tip, keys: keys, side: false) ?? child;

  @override
  Widget build(BuildContext context) {
    final leaving = _leaving;
    if (!widget.open && leaving == null) return const SizedBox.shrink();
    final shown = leaving ?? widget;
    final still = MediaQuery.disableAnimationsOf(context);
    final pane = Listener(
      behavior: HitTestBehavior.opaque,
      onPointerPanZoomStart: _panStart,
      onPointerPanZoomUpdate: _panUpdate,
      onPointerPanZoomEnd: _panEnd,
      onPointerSignal: _signal,
      child: Stack(
        children: [
          Positioned.fill(
            child: DecoratedBox(
              position: DecorationPosition.foreground,
              decoration: BoxDecoration(border: Border(left: BorderSide(color: AtColors.line))),
              child: ColoredBox(
                color: AtColors.bg,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _header(shown),
                    Expanded(child: KeyedSubtree(key: _body, child: shown.child)),
                  ],
                ),
              ),
            ),
          ),
          if (!shown.focus)
            Positioned(top: 0, bottom: 0, left: 0, width: 9, child: _seam()),
        ],
      ),
    );
    return SizedBox(
      width: shown.focus ? null : shown.width,
      child: IgnorePointer(
        ignoring: leaving != null,
        child: AnimatedBuilder(
          animation: Listenable.merge([_shown, _offset]),
          child: pane,
          builder: (context, child) {
            final x = _offset.value;
            final width = shown.focus ? shown.maxWidth : shown.width;
            final faded = x > 0 && width > 0 ? 1 - (x / width).clamp(0.0, 1.0) * 0.6 : 1.0;
            return Opacity(
              key: const Key('desk-pane-fade'),
              opacity: (_shown.value * faded).clamp(0.0, 1.0),
              child: Transform.translate(
                key: const Key('desk-pane-slide'),
                offset: Offset(x + (still ? 0 : 12 * (1 - _shown.value)), 0),
                child: child,
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _header(DeskPaneContainer shown) => Listener(
        key: const Key('desk-pane-head'),
        behavior: HitTestBehavior.opaque,
        onPointerDown: (event) => _down(_Drag.head, event),
        onPointerMove: _move,
        onPointerUp: _up,
        onPointerCancel: _up,
        child: Container(
          constraints: const BoxConstraints(minHeight: 48),
          padding: const EdgeInsets.fromLTRB(AtSpace.space4, AtSpace.space1, AtSpace.space2, AtSpace.space1),
          decoration: BoxDecoration(border: Border(bottom: BorderSide(color: AtColors.line))),
          child: Row(
            children: [
              Expanded(
                child: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(text: shown.accentPrefix, style: TextStyle(color: AtColors.accText)),
                      TextSpan(text: ' › ${shown.rest}'),
                    ],
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AtText.mono,
                ),
              ),
              const SizedBox(width: AtSpace.space1),
              KeyedSubtree(
                key: _full,
                child: _tip(
                  DeskIconButton(
                    key: const Key('desk-pane-full'),
                    label: shown.focus ? 'Back beside the canvas' : 'Full width',
                    shape: DeskShape.full,
                    pressed: shown.focus,
                    onPressed: ({required pointer}) => widget.onToggleFocus(),
                  ),
                  tip: shown.focus ? 'Beside the canvas' : 'Full width',
                  keys: 'F',
                ),
              ),
              const SizedBox(width: AtSpace.space1),
              KeyedSubtree(
                key: _close,
                child: _tip(
                  DeskIconButton(
                    key: const Key('desk-pane-close'),
                    label: 'Close the pane',
                    shape: DeskShape.close,
                    onPressed: widget.onClose,
                  ),
                  tip: 'Close',
                  keys: 'Esc',
                ),
              ),
            ],
          ),
        ),
      );

  Widget _seam() {
    final seam = _Seam(
      held: _drag == _Drag.seam,
      onReset: widget.onResetWidth,
      onDown: (event) => _down(_Drag.seam, event),
      onMove: _move,
      onUp: _up,
    );
    return _tip(seam, tip: 'Drag to resize · double-click resets');
  }
}

class _Seam extends StatefulWidget {
  const _Seam({
    required this.held,
    required this.onReset,
    required this.onDown,
    required this.onMove,
    required this.onUp,
  });

  final bool held;
  final VoidCallback onReset;
  final PointerDownEventListener onDown;
  final PointerMoveEventListener onMove;
  final void Function(PointerEvent) onUp;

  @override
  State<_Seam> createState() => _SeamState();
}

class _SeamState extends State<_Seam> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
        cursor: SystemMouseCursors.resizeColumn,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          key: const Key('desk-pane-seam'),
          behavior: HitTestBehavior.opaque,
          onDoubleTap: widget.onReset,
          child: Listener(
            behavior: HitTestBehavior.opaque,
            onPointerDown: widget.onDown,
            onPointerMove: widget.onMove,
            onPointerUp: widget.onUp,
            onPointerCancel: widget.onUp,
            child: Align(
              alignment: Alignment.centerLeft,
              child: AnimatedContainer(
                duration: AtMotion.tFade,
                width: widget.held ? 2 : 1,
                color: widget.held ? AtColors.ink : (_hovered ? AtColors.mu : const Color(0x00000000)),
              ),
            ),
          ),
        ),
      );
}
