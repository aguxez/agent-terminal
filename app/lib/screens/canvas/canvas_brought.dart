/// What was shared into the app and waits, as the brought-in panel lists it: a
/// tap puts a thing on the canvas, a pull upwards drags it there, and its
/// suggestion files it in one tap. Each of those closes the panel. It is a
/// panel over the canvas, not a route: a route that closes takes the finger
/// that is dragging with it.
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/physics.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../design/focus_ring.dart';
import '../../design/glass.dart';
import '../../design/style.dart';
import '../../design/tokens.dart';
import '../../state/canvas_aside.dart';
import '../insets.dart';
import 'canvas_controller.dart' show canvasSpring;
import 'canvas_desk.dart';
import 'dock_panel.dart';

/// Where on a dragged-out item the finger holds the note it becomes.
const _heldAt = Offset(84, 24);

class BroughtList extends StatelessWidget {
  const BroughtList({required this.items, required this.desk, required this.onClose, super.key});

  final List<TrayItem> items;
  final CanvasDesk desk;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const DockGrab(),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AtSpace.edgeSheet),
            child: Semantics(liveRegion: true, child: Lbl('// brought in · ${items.length}', maxLines: 2)),
          ),
          const SizedBox(height: AtSpace.space2),
          Flexible(
            child: ListView.separated(
              shrinkWrap: true,
              padding: EdgeInsets.fromLTRB(AtSpace.edgeSheet, 0, AtSpace.edgeSheet, bottomGap(context)),
              itemCount: items.length,
              separatorBuilder: (_, _) => const SizedBox(height: AtSpace.space2),
              itemBuilder: (context, i) => BroughtItem(key: ValueKey(items[i].id), item: items[i], desk: desk, onClose: onClose),
            ),
          ),
        ],
      );
}

class BroughtItem extends StatefulWidget {
  const BroughtItem({required this.item, required this.desk, required this.onClose, super.key});

  final TrayItem item;
  final CanvasDesk desk;
  final VoidCallback onClose;

  @override
  State<BroughtItem> createState() => _BroughtItemState();
}

class _BroughtItemState extends State<BroughtItem> {
  int _finger = 0;
  Offset _from = Offset.zero;

  TrayItem get _item => widget.item;

  void _place() {
    if (_item.waiting) return;
    final desk = widget.desk;
    widget.onClose();
    desk.placeBrought(_item.id, desk.inView(0.5, 0.4, -_heldAt));
  }

  void _file() {
    final desk = widget.desk;
    widget.onClose();
    desk.fileBrought(_item);
  }

  void _pull(DragStartDetails details) {
    if (widget.desk.asks() == null || _item.waiting) return;
    final box = context.findRenderObject()! as RenderBox;
    _Pulled(
      overlay: Overlay.of(context, rootOverlay: true),
      desk: widget.desk,
      item: _item,
      pointer: _finger,
      row: box.localToGlobal(Offset.zero),
      // Where the row would be had it followed the finger from the touch.
      pulled: details.globalPosition - _from,
      finger: details.globalPosition,
    );
    unawaited(HapticFeedback.selectionClick());
    widget.onClose();
  }

  @override
  Widget build(BuildContext context) {
    final home = _item.home;
    return SizedBox(
      height: AtSizes.btnH * (MediaQuery.textScalerOf(context).scale(10) / 10).clamp(1.0, 2.0),
      child: Opacity(
      opacity: _item.waiting ? 0.6 : 1,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: AtGlassTokens.tonalWell(),
          borderRadius: BorderRadius.circular(AtGlassRadii.control),
          border: Border.all(color: AtGlassTokens.border()),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Semantics(
              container: true,
              button: true,
              label: '${_item.kind}, ${_item.age}: ${_item.text}. Put it on the canvas.',
              excludeSemantics: true,
              onTap: _place,
              child: FocusRing(
                onActivate: _place,
                child: Listener(
                  onPointerDown: (event) {
                    _finger = event.pointer;
                    _from = event.position;
                  },
                  child: RawGestureDetector(
                    behavior: HitTestBehavior.opaque,
                    excludeFromSemantics: true,
                    gestures: <Type, GestureRecognizerFactory>{
                      _PullUp: GestureRecognizerFactoryWithHandlers<_PullUp>(
                        _PullUp.new,
                        (pull) => pull.onStart = _pull,
                      ),
                    },
                    child: Pressable(
                      onTap: _place,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3),
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Lbl(_item.label),
                            const SizedBox(height: AtSpace.spaceHalf),
                            Text(_item.text.replaceAll('\n', ' '), maxLines: 1, overflow: TextOverflow.ellipsis, style: AtText.mono),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            ),
            if (home != null)
              Semantics(
                container: true,
                button: true,
                label: home.stalled
                    ? '${home.title}, goal ${home.id}, is stalled. Open it first.'
                    : 'File it in ${home.title}, goal ${home.id}',
                excludeSemantics: true,
                onTap: _file,
                child: FocusRing(
                  onActivate: _file,
                  child: Pressable(
                    onTap: _file,
                    child: Container(
                      constraints: const BoxConstraints(minWidth: AtSizes.hit, maxWidth: 168),
                      padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3),
                      decoration: BoxDecoration(border: Border(left: BorderSide(color: AtColors.line))),
                      child: Center(
                        widthFactor: 1,
                        child: HeadCut(
                          head: '→ ${home.name}',
                          tail: TextSpan(children: [
                            TextSpan(text: ' #${home.id}', style: TextStyle(color: AtColors.mu)),
                            if (home.stalled) const TextSpan(text: ' · stalled'),
                          ]),
                          maxLines: 2,
                          style: AtText.mono.copyWith(color: AtColors.ink),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
      ),
    );
  }
}

/// Claims only a pull upwards: downwards stays the panel's and its list's.
class _PullUp extends VerticalDragGestureRecognizer {
  @override
  bool hasSufficientGlobalDistanceToAccept(PointerDeviceKind pointerDeviceKind, double? deviceTouchSlop) =>
      globalDistanceMoved < 0 && super.hasSufficientGlobalDistanceToAccept(pointerDeviceKind, deviceTouchSlop);
}

/// An item pulled out of the panel. It follows the finger by its pointer, not
/// by the row it came from, which leaves with the panel.
class _Pulled {
  _Pulled({
    required OverlayState overlay,
    required this.desk,
    required this.item,
    required this.pointer,
    required Offset row,
    required Offset pulled,
    required this._finger,
  }) : _overlay = overlay {
    final origin = (overlay.context.findRenderObject()! as RenderBox).localToGlobal(Offset.zero);
    _at = ValueNotifier(row + pulled - origin);
    _ghost = OverlayEntry(
      builder: (_) => _GhostFlight(
        at: _at,
        home: row - origin,
        returning: _returning,
        onHome: _gone,
        child: IgnorePointer(child: _DragGhost(item: item)),
      ),
    );
    overlay.insert(_ghost);
    GestureBinding.instance.pointerRouter.addRoute(pointer, _follow);
  }

  final CanvasDesk desk;
  final TrayItem item;
  final int pointer;
  final OverlayState _overlay;
  final _returning = ValueNotifier(false);
  late final ValueNotifier<Offset> _at;
  late final OverlayEntry _ghost;
  Offset _finger;

  void _follow(PointerEvent event) {
    if (event is PointerMoveEvent) {
      _at.value += event.position - _finger;
      _finger = event.position;
    } else if (event is PointerUpEvent) {
      _end(desk.dropAt?.call(event.position));
    } else if (event is PointerCancelEvent) {
      _end(null);
    }
  }

  void _end(Offset? world) {
    GestureBinding.instance.pointerRouter.removeRoute(pointer, _follow);
    if (world != null) {
      _gone();
      desk.placeBrought(item.id, world - _heldAt);
    } else if (MediaQuery.disableAnimationsOf(_overlay.context)) {
      _gone();
    } else {
      _returning.value = true;
    }
  }

  void _gone() {
    _ghost
      ..remove()
      ..dispose();
    _at.dispose();
    _returning.dispose();
  }
}

/// Where the ghost is: under the finger, or, let go where nothing takes it,
/// on BB's spring back to where it was pulled from.
class _GhostFlight extends StatefulWidget {
  const _GhostFlight({
    required this.at,
    required this.home,
    required this.returning,
    required this.onHome,
    required this.child,
  });

  final ValueListenable<Offset> at;
  final Offset home;
  final ValueListenable<bool> returning;
  final VoidCallback onHome;
  final Widget child;

  @override
  State<_GhostFlight> createState() => _GhostFlightState();
}

class _GhostFlightState extends State<_GhostFlight> with SingleTickerProviderStateMixin {
  late final _flight = AnimationController.unbounded(vsync: this);

  @override
  void initState() {
    super.initState();
    widget.returning.addListener(_return);
  }

  void _return() => unawaited(_flight.animateWith(SpringSimulation(canvasSpring, 0, 1, 0)).then((_) => widget.onHome()));

  @override
  void dispose() {
    widget.returning.removeListener(_return);
    _flight.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: Listenable.merge([widget.at, _flight]),
        child: widget.child,
        builder: (_, child) {
          final at = Offset.lerp(widget.at.value, widget.home, _flight.value)!;
          return Positioned(left: at.dx, top: at.dy, width: _heldAt.dx * 2, child: child!);
        },
      );
}

/// The copy of a brought-in thing that follows your finger.
class _DragGhost extends StatelessWidget {
  const _DragGhost({required this.item});

  final TrayItem item;

  // It rides the overlay, outside any screen's text style.
  @override
  Widget build(BuildContext context) => DefaultTextStyle(
        style: AtText.ui,
        child: Transform.scale(
          scale: MediaQuery.disableAnimationsOf(context) ? 1 : 1.03,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3, vertical: 10),
            decoration: BoxDecoration(
          color: AtGlassTokens.tonalWell(),
          borderRadius: BorderRadius.circular(AtGlassRadii.control),
          border: Border.all(color: AtGlassTokens.border()),
        ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Lbl('brought in · ${item.kind}'),
                const SizedBox(height: AtSpace.space1),
                Text(item.text, maxLines: 3, overflow: TextOverflow.ellipsis, style: AtText.small.copyWith(height: 1.4)),
              ],
            ),
          ),
        ),
      );
}
