import 'dart:math' as math;


import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show Material, MaterialType, showModalBottomSheet;

import 'glass.dart';
import 'layout.dart';
import 'tokens.dart';

/// Whether an [atSheet] route is docked on the right (decision BD).
final ValueNotifier<bool> atPaneDocked = ValueNotifier<bool>(false);

/// What each canvas on screen gives up on the right to a goal docked beside
/// it, asked when a sheet opens so it stays over the canvas's own column.
final Set<ValueGetter<double>> atGoalLanes = {};

/// Marks the three-region desktop shell (decision CQ) so [AtPaneSeat] gives up
/// no extra column when [atSheet] opens a right-hand overlay pane, and [atSheet]
/// reads the root window width rather than an inner region's [MediaQuery].
class AtDeskScope extends InheritedWidget {
  const AtDeskScope({super.key, this.active = true, required super.child});

  final bool active;

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AtDeskScope>()?.active ?? false;

  @override
  bool updateShouldNotify(AtDeskScope old) => old.active != active;
}

/// Tells a sheet body it is drawn in a docked pane rather than in a bottom
/// sheet: no grab bar, no top edge, because the pane has a left one.
class AtPaneScope extends InheritedWidget {
  const AtPaneScope({super.key, required this.docked, required super.child});

  final bool docked;

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AtPaneScope>()?.docked ?? false;

  @override
  bool updateShouldNotify(AtPaneScope old) => old.docked != docked;
}

/// The column a screen gives up while a pane is docked, animated unless
/// [still]. Zero on a phone, and zero whenever nothing is docked.
class AtPaneSeat extends StatelessWidget {
  const AtPaneSeat({super.key, this.localDocked = false, this.still = false, required this.child});

  final bool localDocked;
  final bool still;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: atPaneDocked,
      builder: (context, docked, child) {
        final onDesk = AtDeskScope.of(context);
        final size = MediaQuery.sizeOf(context);
        final seat = !onDesk && (localDocked || docked) && atDocksBeside(size.width, size.height)
            ? atPaneWidth(size.width)
            : 0.0;
        return AnimatedPadding(
          padding: EdgeInsets.only(right: seat),
          duration: still || MediaQuery.disableAnimationsOf(context) ? Duration.zero : AtMotion.tEnter,
          curve: AtMotion.easeOut,
          child: child,
        );
      },
      child: child,
    );
  }
}

/// Opens a sheet: a bottom sheet on a phone or a medium window, and a pane
/// docked on the right on an expanded one (decision BD). Same body either way,
/// same return value, so every caller keeps its shape.
Future<T?> atSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  Color? backgroundColor,
  Color? barrierColor,
  bool isScrollControlled = false,
  AnimationStyle? sheetAnimationStyle,
  bool enableDrag = true,
}) async {
  if (AtDeskScope.of(context)) {
    final navigator = Navigator.of(context);
    final rootWidth = MediaQuery.sizeOf(navigator.context).width;
    return navigator.push<T>(_AtPaneRoute<T>(builder: builder, width: atPaneWidth(rootWidth)));
  }
  final size = MediaQuery.sizeOf(context);
  final width = size.width;
  final beside =
      atDocksBeside(size.width, size.height) ? atGoalLanes.fold(0.0, (most, lane) => math.max(most, lane())) : 0.0;
  if (beside > 0) {
    return showModalBottomSheet<T>(
      context: context,
      backgroundColor: backgroundColor ?? const Color(0x00000000),
      barrierColor: barrierColor,
      isScrollControlled: isScrollControlled,
      sheetAnimationStyle: sheetAnimationStyle,
      enableDrag: enableDrag,
      constraints: BoxConstraints.tightFor(width: width),
      builder: (context) => Padding(
        padding: EdgeInsets.only(right: beside),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [SizedBox(width: atColumnMax(width - beside), child: Builder(builder: builder))],
        ),
      ),
    );
  }
  if (!atDocksBeside(size.width, size.height)) {
    return showModalBottomSheet<T>(
      context: context,
      backgroundColor: backgroundColor ?? const Color(0x00000000),
      barrierColor: barrierColor,
      isScrollControlled: isScrollControlled,
      sheetAnimationStyle: sheetAnimationStyle,
      enableDrag: enableDrag,
      // A sheet belongs to the column under it, not to the whole window
      // (decision BD): 412 is the phone, 820 and a phone in landscape are 720.
      // Tight, so the sheet still fills that column instead of hugging its text.
      constraints: BoxConstraints.tightFor(width: atColumnMax(width)),
      builder: builder,
    );
  }
  atPaneDocked.value = true;
  try {
    return await Navigator.of(context).push<T>(_AtPaneRoute<T>(builder: builder, width: atPaneWidth(width)));
  } finally {
    atPaneDocked.value = false;
  }
}

/// A pane, not a sheet: it comes in from the right, takes the full height, and
/// has no scrim. Dismissal is Back, or a tap on what is beside it.
final class _AtPaneRoute<T> extends PopupRoute<T> {
  _AtPaneRoute({required this.builder, required this.width});

  final WidgetBuilder builder;
  final double width;

  @override
  Color? get barrierColor => null;

  @override
  bool get barrierDismissible => true;

  @override
  String get barrierLabel => 'Dismiss';

  @override
  Duration get transitionDuration => AtMotion.tEnter;

  @override
  Duration get reverseTransitionDuration => AtMotion.tExit;

  @override
  Widget buildPage(BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation) {
    return Align(
      alignment: Alignment.centerRight,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: AtPaneScope(
          docked: true,
          child: SizedBox(
            width: width,
            height: double.infinity,
            child: AtGlass(
              borderRadius: AtGlassRadii.chrome,
              strong: true,
              child: Material(
                type: MaterialType.transparency,
                child: SafeArea(left: false, child: Builder(builder: builder)),
              ),
            ),
          ),
        ),
      ),
    );
  }

  CurvedAnimation? _slide;

  @override
  void dispose() {
    _slide?.dispose();
    super.dispose();
  }

  @override
  Widget buildTransitions(
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    return SlideTransition(
      position: Tween(begin: const Offset(1, 0), end: Offset.zero).animate(
        _slide ??= CurvedAnimation(parent: animation, curve: AtMotion.easeOut, reverseCurve: AtMotion.reverseEaseOut),
      ),
      child: child,
    );
  }
}
