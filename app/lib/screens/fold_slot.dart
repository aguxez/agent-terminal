/// The slot a foot's or a log's line folds in and out of.
library;

import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import '../design/tokens.dart';

/// A line's place in a foot or a log (decisions AI, BS): a goal's reply
/// line, the hold's buttons, the board line. Simply there when its screen opens;
/// when a line turns up while you watch it grows in with its words 60 ms
/// behind, and when it goes the words go at once and the space closes on the
/// ease-in-out. A row naming something else just changes.
class FoldSlot extends StatefulWidget {
  const FoldSlot({required this.row, this.grow = true, super.key});

  /// Null closes the slot.
  final Widget? row;

  /// False for a line the board's own output brings: it lands without motion
  /// and only folds shut.
  final bool grow;

  @override
  State<FoldSlot> createState() => _FoldSlotState();
}

class _FoldSlotState extends State<FoldSlot> with SingleTickerProviderStateMixin {
  late final _open = AnimationController(vsync: this, duration: AtMotion.tEnter, reverseDuration: AtMotion.tClose)
    ..addStatusListener((status) {
      if (status.isDismissed && mounted) setState(() {});
    });
  late final _size = CurvedAnimation(
    parent: _open,
    curve: AtMotion.easeOut,
    reverseCurve: const FlippedCurve(AtMotion.easeInOut),
  );

  /// 60 ms into the 260 coming in; gone in the first 120 of the 220 going out.
  late final _words = CurvedAnimation(
    parent: _open,
    curve: const Interval(0.23, 1, curve: AtMotion.easeOut),
    reverseCurve: const Interval(0.45, 1),
  );

  /// The row the slot keeps drawing while it closes.
  Widget? _last;

  @override
  void initState() {
    super.initState();
    if (widget.row != null) _open.value = 1;
  }

  @override
  void didUpdateWidget(FoldSlot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((widget.row == null) == (oldWidget.row == null)) return;
    if (MediaQuery.disableAnimationsOf(context) || (!widget.grow && widget.row != null)) {
      _open.value = widget.row == null ? 0 : 1;
    } else if (widget.row == null) {
      _open.reverse();
    } else {
      _open.forward();
    }
  }

  @override
  void dispose() {
    _words.dispose();
    _size.dispose();
    _open.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final row = _last = widget.row ?? _last;
    if (row == null || widget.row == null && _open.isDismissed) return const SizedBox.shrink();
    // A row folding shut is still drawn but no longer answers: its tap is spent.
    return ExcludeFocus(excluding: widget.row == null, child: IgnorePointer(
      ignoring: widget.row == null,
      child: SizeTransition(
        sizeFactor: _size,
        alignment: Alignment.topCenter,
        child: AnimatedBuilder(
          animation: _words,
          builder: (context, child) {
            final t = _words.value;
            final blur = _open.status == AnimationStatus.forward ? 2 * (1 - t) : 0.0;
            return Opacity(
              opacity: t,
              child: Transform.translate(
                offset: Offset(0, blur * 2),
                // Always there: a child that changes parent is built again.
                child: ImageFiltered(
                  enabled: blur > 0.05,
                  imageFilter: ui.ImageFilter.blur(sigmaX: blur, sigmaY: blur),
                  child: child,
                ),
              ),
            );
          },
          child: row,
        ),
      ),
    ));
  }
}
