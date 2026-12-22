/// The canvas's head: back to Home, where you are, the one count of what waits
/// for you, `fit`, and the channel's settings (decision BU).
library;

import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../design/focus_ring.dart';
import '../../design/glass.dart';
import '../../design/style.dart';
import '../../design/tokens.dart';
import 'goal_region.dart' show QuietMark;

class CanvasHead extends StatelessWidget {
  const CanvasHead({
    required this.where,
    required this.name,
    required this.onBack,
    this.showBack = true,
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

  /// False on the desk, where the rail is Home (decision CQ).
  final bool showBack;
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
    return Padding(
      padding: const EdgeInsets.fromLTRB(AtSpace.space3, AtSpace.space2, AtSpace.space3, AtSpace.space1),
      child: AtGlass(
        borderRadius: AtGlassRadii.chrome,
        strong: true,
        padding: EdgeInsets.fromLTRB(showBack ? AtSpace.space1 : AtSpace.space3, 4, AtSpace.space2, 4),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: LayoutBuilder(builder: (context, box) {
            final back = TextFieldTapRegion(
              // Back closes what is open a layer at a time, so its tap must not
              // also count as a tap away from the note being typed.
              child: _Key(label: 'Back to Home', onTap: onBack, child: const Glyph(GlyphShape.back)),
            );
            final title = Expanded(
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
            );
            final count = waiting > 0 ? '$waiting' : '$moved moved';
            final needBadge = questions > 0;
            final keys = [
              if (waiting + moved > 0 && onWaiting != null) ...[
                _Key(
                  label: '$said. Go through them, questions first.',
                  onTap: onWaiting!,
                  padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3),
                  fill: needBadge ? AtColors.need : AtGlassTokens.tonalWell(),
                  borderColor: needBadge ? AtColors.needInk : AtGlassTokens.border(),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (needBadge) ...[
                        const StatusDot(blocked: true),
                        const SizedBox(width: AtSpace.space2),
                      ] else if (waiting > 0) ...[
                        const QuietMark(),
                        const SizedBox(width: AtSpace.space2),
                      ],
                      Text(
                        count,
                        style: AtText.mono.copyWith(
                          color: needBadge ? AtColors.needInk : AtColors.ink,
                          fontWeight: needBadge ? FontWeight.w500 : null,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: AtSpace.space1),
              ],
              if (onFit case final fit?) ...[
                _Key(
                  label: 'Show the whole workspace',
                  onTap: fit,
                  padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3),
                  fill: AtGlassTokens.tonalWell(),
                  borderColor: AtGlassTokens.border(),
                  child: Text('fit', style: AtText.mono.copyWith(color: AtColors.mu)),
                ),
                const SizedBox(width: AtSpace.space1),
              ],
            ];
            final settings = onSettings == null
                ? const SizedBox.square(dimension: AtSizes.hit)
                : _Key(
                    label: 'Channel settings',
                    onTap: onSettings!,
                    fill: AtGlassTokens.tonalWell(),
                    borderColor: AtGlassTokens.border(),
                    child: Glyph(GlyphShape.settings, size: 18, color: AtColors.mu),
                  );
            var taken = AtSizes.hit + (showBack ? AtSizes.hit + AtSpace.space1 : 0);
            if (waiting + moved > 0 && onWaiting != null) {
              taken += lineWidth(context, count, AtText.mono) + 2 * AtSpace.space3 + AtSpace.space1;
              if (waiting > 0) taken += StatusDot.size + AtSpace.space2;
            }
            if (onFit != null) {
              taken += math.max(AtSizes.hit, lineWidth(context, 'fit', AtText.mono) + 2 * AtSpace.space3) + AtSpace.space1;
            }
            final start = [if (showBack) ...[back, const SizedBox(width: AtSpace.space1)], title];
            // At large text on a narrow phone the keys take a line of their own
            // rather than squeeze the workspace's name away.
            return box.maxWidth - taken >= _nameRoom
                ? Row(children: [...start, ...keys, settings])
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Row(children: [...start, settings]),
                      const SizedBox(height: AtSpace.space1),
                      Row(mainAxisAlignment: MainAxisAlignment.end, children: keys),
                    ],
                  );
          }),
        ),
      ),
    );
  }

  /// The least of the name worth keeping beside the keys.
  static const _nameRoom = 96.0;
}

/// A control in the head, at least 44px both ways.
class _Key extends StatelessWidget {
  const _Key({
    required this.label,
    required this.onTap,
    required this.child,
    this.padding = EdgeInsets.zero,
    this.fill,
    this.borderColor,
  });

  final String label;
  final VoidCallback onTap;
  final Widget child;
  final EdgeInsets padding;
  final Color? fill;
  final Color? borderColor;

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
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: fill,
                  borderRadius: BorderRadius.circular(AtGlassRadii.pill),
                  border: borderColor == null ? null : Border.all(color: borderColor!),
                ),
                child: Padding(padding: padding, child: Center(widthFactor: 1, heightFactor: 1, child: child)),
              ),
            ),
          ),
        ),
      );
}
