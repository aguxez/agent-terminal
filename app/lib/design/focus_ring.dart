/// The design's focus mark: a 2px ink outline, 2px off the control, while a
/// keyboard is on it.
library;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'tokens.dart';

class FocusRing extends StatefulWidget {
  const FocusRing({
    required this.child,
    required this.onActivate,
    this.focusNode,
    this.onKey,
    this.autofocus = false,
    this.color,
    this.inside = false,
    this.covers = true,
    super.key,
  });

  final Widget child;

  /// Enter or Space; null while the control is off.
  final VoidCallback? onActivate;
  final FocusNode? focusNode;

  /// Keys the control takes besides activation.
  final Map<LogicalKeyboardKey, VoidCallback>? onKey;
  final bool autofocus;

  /// Null is ink, the design's ring on every ground but an ink one.
  final Color? color;

  /// Drawn within the control's edge, for one at the edge of what clips it.
  final bool inside;

  /// This ring is the control's one keyboard stop, so a pressable under it
  /// adds none of its own.
  final bool covers;

  static bool covering(BuildContext context) => context.getInheritedWidgetOfExactType<_Covered>() != null;

  @override
  State<FocusRing> createState() => _FocusRingState();
}

class _FocusRingState extends State<FocusRing> {
  bool _shown = false;

  @override
  Widget build(BuildContext context) => FocusableActionDetector(
        focusNode: widget.focusNode,
        autofocus: widget.autofocus,
        enabled: widget.onActivate != null,
        onShowFocusHighlight: (shown) => setState(() => _shown = shown),
        shortcuts: {
          for (final key in widget.onKey?.keys ?? const <LogicalKeyboardKey>[]) SingleActivator(key): _KeyIntent(key),
        },
        actions: {
          ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => widget.onActivate?.call()),
          _KeyIntent: CallbackAction<_KeyIntent>(onInvoke: (intent) => widget.onKey?[intent.key]?.call()),
        },
        child: Stack(
          clipBehavior: Clip.none,
          fit: StackFit.passthrough,
          children: [
            widget.covers ? _Covered(child: widget.child) : widget.child,
            if (_shown)
              Positioned(
                left: widget.inside ? 0 : -4,
                top: widget.inside ? 0 : -4,
                right: widget.inside ? 0 : -4,
                bottom: widget.inside ? 0 : -4,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(border: Border.all(color: widget.color ?? AtColors.ink, width: 2)),
                  ),
                ),
              ),
          ],
        ),
      );
}

class _Covered extends InheritedWidget {
  const _Covered({required super.child});

  @override
  bool updateShouldNotify(_Covered oldWidget) => false;
}

class _KeyIntent extends Intent {
  const _KeyIntent(this.key);

  final LogicalKeyboardKey key;
}
