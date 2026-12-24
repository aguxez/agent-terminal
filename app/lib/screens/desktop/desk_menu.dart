/// The desk's context menu, grown from where it was asked for (decision CQ).
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../design/native_overlay.dart';
import '../../design/style.dart';
import '../../design/tokens.dart';

const _menuIn = Duration(milliseconds: 150);
const _menuMargin = 8.0;

sealed class DeskMenuItem {
  const DeskMenuItem();
}

final class DeskMenuHeader extends DeskMenuItem {
  const DeskMenuHeader(this.label);

  final String label;
}

final class DeskMenuAction extends DeskMenuItem {
  const DeskMenuAction(this.label, {required this.onSelected, this.note, this.disabled = false});

  final String label;
  final String? note;
  final bool disabled;
  final VoidCallback onSelected;
}

final class DeskMenuSeparator extends DeskMenuItem {
  const DeskMenuSeparator();
}

/// Opens [items] at [position], in global coordinates. Asked for with the
/// keyboard it is there at once.
Future<void> showDeskMenu(
  BuildContext context, {
  required Offset position,
  required List<DeskMenuItem> items,
  bool fromKeyboard = false,
}) async {
  final navigator = Navigator.of(context, rootNavigator: true);
  final overlay = navigator.overlay?.context.findRenderObject();
  final at = overlay is RenderBox ? overlay.globalToLocal(position) : position;
  final chosen = await navigator.push(_DeskMenuRoute(at: at, items: items, fromKeyboard: fromKeyboard));
  chosen?.onSelected();
}

class _DeskMenuRoute extends PopupRoute<DeskMenuAction> {
  _DeskMenuRoute({required this.at, required this.items, required this.fromKeyboard});

  final Offset at;
  final List<DeskMenuItem> items;
  final bool fromKeyboard;

  @override
  Color? get barrierColor => null;

  @override
  bool get barrierDismissible => true;

  @override
  String get barrierLabel => 'Dismiss menu';

  // The menu runs its own entrance: it leaves at once.
  @override
  Duration get transitionDuration => Duration.zero;

  @override
  Widget buildPage(BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation) =>
      _DeskMenu(at: at, items: items, fromKeyboard: fromKeyboard);
}

class _DeskMenu extends StatefulWidget {
  const _DeskMenu({required this.at, required this.items, required this.fromKeyboard});

  final Offset at;
  final List<DeskMenuItem> items;
  final bool fromKeyboard;

  @override
  State<_DeskMenu> createState() => _DeskMenuState();
}

class _DeskMenuState extends State<_DeskMenu> with SingleTickerProviderStateMixin {
  late final _enter = AnimationController(vsync: this, duration: _menuIn, animationBehavior: AnimationBehavior.preserve);
  late final _eased = CurvedAnimation(parent: _enter, curve: AtMotion.easeOut);
  final _origin = _Origin();
  late final List<DeskMenuAction> _enabled = [
    for (final item in widget.items)
      if (item case DeskMenuAction(disabled: false)) item,
  ];

  var _active = 0;
  late var _lit = widget.fromKeyboard;

  @override
  void initState() {
    super.initState();
    widget.fromKeyboard ? _enter.value = 1 : unawaited(_enter.forward());
  }

  @override
  void dispose() {
    _eased.dispose();
    _enter.dispose();
    super.dispose();
  }

  void _move(int by) {
    if (_enabled.isEmpty) return;
    setState(() {
      _active = (_active + by) % _enabled.length;
      _lit = true;
    });
  }

  void _choose(DeskMenuAction action) => Navigator.of(context).pop(action);

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowDown:
        _move(1);
      case LogicalKeyboardKey.arrowUp:
        _move(-1);
      case LogicalKeyboardKey.enter || LogicalKeyboardKey.numpadEnter || LogicalKeyboardKey.space:
        if (event is KeyDownEvent && _enabled.isNotEmpty) _choose(_enabled[_active]);
      case LogicalKeyboardKey.escape || LogicalKeyboardKey.tab:
        if (event is KeyDownEvent) Navigator.of(context).pop();
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    final overlayStyle = platformOverlayStyleOf(context);
    final menu = Semantics(
      container: true,
      explicitChildNodes: true,
      child: NativeMenuSurface(
        radius: 16,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 220, maxWidth: 320),
          child: IntrinsicWidth(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [for (final item in widget.items) _row(item, overlayStyle)],
              ),
            ),
          ),
        ),
      ),
    );
    return Focus(
      autofocus: true,
      onKeyEvent: _key,
      child: CustomSingleChildLayout(
        delegate: _MenuPlace(at: widget.at, origin: _origin),
        child: AnimatedBuilder(
          animation: _eased,
          child: menu,
          builder: (context, child) => Opacity(
            opacity: _eased.value,
            child: still
                ? child
                : Transform.scale(
                    key: const ValueKey('desk-menu-scale'),
                    scale: 0.95 + 0.05 * _eased.value, alignment: _origin.value, child: child),
          ),
        ),
      ),
    );
  }

  Widget _row(DeskMenuItem item, PlatformOverlayStyle overlayStyle) => switch (item) {
        DeskMenuHeader(:final label) => Padding(
            padding: const EdgeInsets.fromLTRB(AtSpace.space3, AtSpace.space2, AtSpace.space3, AtSpace.space1),
            child: Lbl(label, maxLines: 2),
          ),
        DeskMenuSeparator() => Padding(
            padding: const EdgeInsets.symmetric(horizontal: AtSpace.space2, vertical: AtSpace.space1),
            child: Rule(color: NativeOverlayChrome.separatorColor(overlayStyle)),
          ),
        final DeskMenuAction action => _action(action, overlayStyle),
      };

  Widget _action(DeskMenuAction action, PlatformOverlayStyle overlayStyle) {
    final index = _enabled.indexOf(action);
    final lit = _lit && index >= 0 && index == _active;
    final note = action.note;
    return MergeSemantics(
      child: Semantics(
        button: true,
        enabled: !action.disabled,
        child: MouseRegion(
          cursor: action.disabled ? SystemMouseCursors.basic : SystemMouseCursors.click,
          onEnter: (_) {
            if (index >= 0) {
              setState(() {
                _active = index;
                _lit = true;
              });
            }
          },
          onExit: (_) {
            if (index == _active) setState(() => _lit = false);
          },
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: action.disabled ? null : () => _choose(action),
            child: Container(
              constraints: const BoxConstraints(minHeight: 36),
              padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3),
              decoration: BoxDecoration(
                color: lit ? NativeOverlayChrome.hoverFill(overlayStyle) : null,
                borderRadius: BorderRadius.circular(NativeOverlayChrome.itemRadius(overlayStyle)),
              ),
              child: Row(
                spacing: AtSpace.space3,
                children: [
                  Expanded(
                    child: Text(
                      action.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AtText.small.copyWith(
                        color: action.disabled ? AtColors.mu : AtColors.ink,
                        decoration: TextDecoration.none,
                      ),
                    ),
                  ),
                  if (note != null)
                    ConstrainedBox(constraints: const BoxConstraints(maxWidth: 176), child: Lbl(note)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The corner the menu grows from, known once it is laid out.
class _Origin {
  Alignment value = Alignment.topLeft;
}

class _MenuPlace extends SingleChildLayoutDelegate {
  _MenuPlace({required this.at, required this.origin});

  final Offset at;
  final _Origin origin;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      constraints.loosen().deflate(const EdgeInsets.all(_menuMargin));

  @override
  Offset getPositionForChild(Size size, Size child) {
    final left = math.min(at.dx, size.width - child.width - _menuMargin);
    final top = math.min(at.dy, size.height - child.height - _menuMargin);
    // Pushed back from an edge, it grows from the far side.
    origin.value = Alignment(left < at.dx ? 1 : -1, top < at.dy ? 1 : -1);
    return Offset(math.max(_menuMargin, left), math.max(_menuMargin, top));
  }

  @override
  bool shouldRelayout(_MenuPlace old) => at != old.at;
}
