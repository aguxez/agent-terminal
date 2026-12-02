/// The design's focus mark: a 2px ink outline, 2px off the control, while a
/// keyboard is on it.
library;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../design/tokens.dart';

class FocusRing extends StatefulWidget {
  const FocusRing({required this.child, required this.onActivate, this.focusNode, this.onKey, super.key});

  final Widget child;

  /// Enter or Space; null while the control is off.
  final VoidCallback? onActivate;
  final FocusNode? focusNode;

  /// Keys the control takes besides activation.
  final Map<LogicalKeyboardKey, VoidCallback>? onKey;

  @override
  State<FocusRing> createState() => _FocusRingState();
}

class _FocusRingState extends State<FocusRing> {
  bool _shown = false;

  @override
  Widget build(BuildContext context) => FocusableActionDetector(
        focusNode: widget.focusNode,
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
            widget.child,
            if (_shown)
              Positioned(
                left: -4,
                top: -4,
                right: -4,
                bottom: -4,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(border: Border.all(color: AtColors.ink, width: 2)),
                  ),
                ),
              ),
          ],
        ),
      );
}

class _KeyIntent extends Intent {
  const _KeyIntent(this.key);

  final LogicalKeyboardKey key;
}
