/// The desk's tooltips: a delay for the first, none for the next (decision CQ).
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/widgets.dart';

import '../../design/glass.dart';
import '../../design/style.dart';
import '../../design/tokens.dart';
import 'desk_kbd.dart';

const deskTipDelay = Duration(milliseconds: 480);

/// How long after one tooltip leaves the next still opens at once.
const deskTipWarm = Duration(milliseconds: 400);

const _tipIn = Duration(milliseconds: 125);
const _tipMargin = 8.0;
const _tipGap = 6.0;

/// Whether a tooltip left the screen just now.
class DeskTooltipController {
  Timer? _cooling;

  bool get warm => _cooling?.isActive ?? false;

  void left() {
    _cooling?.cancel();
    _cooling = Timer(deskTipWarm, () {});
  }

  void dispose() => _cooling?.cancel();
}

/// The tooltips under one group share their warm-up window.
class DeskTooltipGroup extends StatefulWidget {
  const DeskTooltipGroup({required this.child, super.key});

  final Widget child;

  static DeskTooltipController? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<_DeskTooltipScope>()?.controller;

  @override
  State<DeskTooltipGroup> createState() => _DeskTooltipGroupState();
}

class _DeskTooltipGroupState extends State<DeskTooltipGroup> {
  final _controller = DeskTooltipController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _DeskTooltipScope(controller: _controller, child: widget.child);
}

class _DeskTooltipScope extends InheritedWidget {
  const _DeskTooltipScope({required this.controller, required super.child});

  final DeskTooltipController controller;

  @override
  bool updateShouldNotify(_DeskTooltipScope old) => controller != old.controller;
}

/// A tooltip for a pointer; a finger never opens it.
class DeskTooltip extends StatefulWidget {
  const DeskTooltip({required this.message, required this.child, this.detail, this.keys, this.side = false, super.key});

  /// Empty shows nothing.
  final String message;

  /// A second, mono line.
  final String? detail;
  final String? keys;

  /// Beside the child, as the collapsed rail's are, rather than under it.
  final bool side;
  final Widget child;

  @override
  State<DeskTooltip> createState() => _DeskTooltipState();
}

class _DeskTooltipState extends State<DeskTooltip> with SingleTickerProviderStateMixin {
  final _portal = OverlayPortalController();
  // Reduced motion keeps the fade at its length and drops only the scale.
  late final _enter = AnimationController(vsync: this, duration: _tipIn, animationBehavior: AnimationBehavior.preserve);
  late final _eased = CurvedAnimation(parent: _enter, curve: AtMotion.easeOut);
  final _origin = _Origin();
  Timer? _waiting;
  Rect _anchor = Rect.zero;
  DeskTooltipController? _group;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _group = DeskTooltipGroup.maybeOf(context);
  }

  @override
  void didUpdateWidget(DeskTooltip old) {
    super.didUpdateWidget(old);
    if (widget.message.isEmpty) _hide();
  }

  @override
  void dispose() {
    _waiting?.cancel();
    if (_portal.isShowing) _group?.left();
    _eased.dispose();
    _enter.dispose();
    super.dispose();
  }

  void _over(PointerDeviceKind kind) {
    if (kind == PointerDeviceKind.touch || widget.message.isEmpty) return;
    _waiting?.cancel();
    if (_group?.warm ?? false) {
      _show(instant: true);
    } else {
      _waiting = Timer(deskTipDelay, () => _show(instant: false));
    }
  }

  void _show({required bool instant}) {
    if (!mounted) return;
    final box = context.findRenderObject();
    final overlay = Overlay.of(context).context.findRenderObject();
    if (box is! RenderBox || overlay is! RenderBox || !box.attached) return;
    _anchor = box.localToGlobal(Offset.zero, ancestor: overlay) & box.size;
    instant ? _enter.value = 1 : unawaited(_enter.forward(from: 0));
    setState(_portal.show);
  }

  void _hide() {
    _waiting?.cancel();
    if (!_portal.isShowing) return;
    _group?.left();
    _portal.hide();
    _enter.value = 0;
  }

  @override
  Widget build(BuildContext context) => OverlayPortal(
        controller: _portal,
        overlayChildBuilder: _tip,
        child: MouseRegion(
          onEnter: (event) => _over(event.kind),
          onExit: (_) => _hide(),
          child: Listener(
            behavior: HitTestBehavior.translucent,
            onPointerDown: (_) => _hide(),
            child: Semantics(tooltip: widget.message, child: widget.child),
          ),
        ),
      );

  Widget _tip(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    final detail = widget.detail;
    final keys = widget.keys;
    final text = AtText.small.copyWith(color: AtColors.ink, height: AtType.leadingUi, decoration: TextDecoration.none);
    final tip = AtGlass(
      borderRadius: AtGlassRadii.pill,
      strong: true,
      padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3, vertical: 6),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 280),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: AtSpace.space2,
          children: [
            Flexible(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(widget.message, style: text),
                  if (detail != null)
                    Text(detail, style: AtText.label.copyWith(color: AtColors.mu, decoration: TextDecoration.none)),
                ],
              ),
            ),
            if (keys != null) DeskKbd(keys),
          ],
        ),
      ),
    );
    return Positioned.fill(
      child: IgnorePointer(
        child: CustomSingleChildLayout(
          delegate: _TipPlace(anchor: _anchor, side: widget.side, origin: _origin),
          child: AnimatedBuilder(
            animation: _eased,
            child: tip,
            builder: (context, child) => Opacity(
              opacity: _eased.value,
              child: still
                  ? child
                  : Transform.scale(
                    key: const ValueKey('desk-tip-scale'),
                    scale: 0.97 + 0.03 * _eased.value, alignment: _origin.value, child: child),
            ),
          ),
        ),
      ),
    );
  }
}

/// Where the tip grows from, known once it is laid out.
class _Origin {
  Alignment value = Alignment.topCenter;
}

class _TipPlace extends SingleChildLayoutDelegate {
  _TipPlace({required this.anchor, required this.side, required this.origin});

  final Rect anchor;
  final bool side;
  final _Origin origin;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      constraints.loosen().deflate(const EdgeInsets.all(_tipMargin));

  @override
  Offset getPositionForChild(Size size, Size child) {
    var left = side ? anchor.right + _tipMargin : anchor.center.dx - child.width / 2;
    var top = side ? anchor.center.dy - child.height / 2 : anchor.bottom + _tipGap;
    final above = !side && top + child.height > size.height - _tipMargin;
    if (above) top = anchor.top - child.height - _tipGap;
    left = math.max(_tipMargin, math.min(left, size.width - child.width - _tipMargin));
    top = math.max(_tipMargin, math.min(top, size.height - child.height - _tipMargin));
    origin.value = side
        ? Alignment.centerLeft
        : above
            ? Alignment.bottomCenter
            : Alignment.topCenter;
    return Offset(left, top);
  }

  @override
  bool shouldRelayout(_TipPlace old) => anchor != old.anchor || side != old.side;
}
