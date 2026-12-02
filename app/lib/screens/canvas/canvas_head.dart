/// The canvas's head: back to Home, where you are, the one count of what waits
/// for you, `fit`, and the channel's settings (decision BU).
library;

import 'package:flutter/widgets.dart';

import '../../design/style.dart';
import '../../design/tokens.dart';
import '../focus_ring.dart';
import 'goal_region.dart' show QuietMark;

class CanvasHead extends StatelessWidget {
  const CanvasHead({
    required this.where,
    required this.name,
    required this.onBack,
    this.questions = 0,
    this.waiting = 0,
    this.moved = 0,
    this.said = '',
    this.onWaiting,
    this.onFit,
    this.onSettings,
    super.key,
  });

  /// `// devbox [ pi ]`.
  final String where;
  final String name;
  final VoidCallback onBack;
  final int questions;

  /// What waits on you: questions, stalled goals and finished work.
  final int waiting;

  /// Goals that only moved: the count reads `3 moved` while nothing waits.
  final int moved;

  /// `1 question, 2 stalled, 3 moved`.
  final String said;

  /// Opens the dock on what comes next.
  final VoidCallback? onWaiting;

  /// Null where there is no canvas to fit.
  final VoidCallback? onFit;

  /// Null when the host can't read the settings: the slot stays empty.
  final VoidCallback? onSettings;

  @override
  Widget build(BuildContext context) {
    return Container(
      constraints: const BoxConstraints(minHeight: 56),
      padding: const EdgeInsets.fromLTRB(AtSpace.space1, 0, AtSpace.space2, 0),
      decoration: BoxDecoration(border: Border(bottom: BorderSide(color: AtColors.line))),
      child: Row(
        children: [
          // Back closes what is open a layer at a time, so its tap must not
          // also count as a tap away from the note being typed.
          TextFieldTapRegion(child: _Key(label: 'Back to Home', onTap: onBack, child: const Glyph(GlyphShape.back))),
          const SizedBox(width: AtSpace.space1),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Lbl(where, color: AtColors.accText),
                const SizedBox(height: AtSpace.spaceHalf),
                Semantics(
                  header: true,
                  child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: AtText.ui),
                ),
              ],
            ),
          ),
          if (waiting + moved > 0 && onWaiting != null)
            _Key(
              label: '$said. Go through them, questions first.',
              onTap: onWaiting!,
              padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (questions > 0) ...[
                    const StatusDot(blocked: true),
                    const SizedBox(width: AtSpace.space2),
                  ] else if (waiting > 0) ...[
                    const QuietMark(),
                    const SizedBox(width: AtSpace.space2),
                  ],
                  Text(waiting > 0 ? '$waiting' : '$moved moved', style: AtText.mono.copyWith(color: AtColors.ink)),
                ],
              ),
            ),
          if (onFit case final fit?)
            _Key(
              label: 'Show the whole workspace',
              onTap: fit,
              padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3),
              child: Text('fit', style: AtText.mono.copyWith(color: AtColors.mu)),
            ),
          if (onSettings case final open?)
            _Key(label: 'Channel settings', onTap: open, child: Glyph(GlyphShape.settings, size: 18, color: AtColors.mu))
          else
            const SizedBox.square(dimension: AtSizes.hit),
        ],
      ),
    );
  }

}

/// A control in the head, at least 44px both ways.
class _Key extends StatelessWidget {
  const _Key({required this.label, required this.onTap, required this.child, this.padding = EdgeInsets.zero});

  final String label;
  final VoidCallback onTap;
  final Widget child;
  final EdgeInsets padding;

  @override
  Widget build(BuildContext context) => Semantics(
        container: true,
        button: true,
        label: label,
        excludeSemantics: true,
        onTap: onTap,
        child: FocusRing(
          onActivate: onTap,
          child: Pressable(
            onTap: onTap,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: AtSizes.hit, minHeight: AtSizes.hit),
              child: Padding(padding: padding, child: Center(widthFactor: 1, heightFactor: 1, child: child)),
            ),
          ),
        ),
      );
}
