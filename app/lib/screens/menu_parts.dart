/// What the workspace and agent menus share: rows, notes, and the blur that
/// carries one level of a menu into the next.
library;

import 'dart:ui' show ImageFilter;

import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';

/// The list: a hairline over the first row, under each of them.
class MenuRows extends StatelessWidget {
  const MenuRows({required this.children, super.key});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Container(
        margin: const EdgeInsets.only(top: 12),
        decoration: const BoxDecoration(
          border: Border(top: BorderSide(color: AtColors.line)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: children,
        ),
      );
}

class MenuRow extends StatelessWidget {
  const MenuRow({
    required this.name,
    required this.detail,
    required this.action,
    required this.semanticsLabel,
    this.leading,
    this.onTap,
    super.key,
  });

  final String name;
  final String detail;

  /// `›` to go deeper, `start` to do it; `starting …` while the host works.
  final String action;
  final String semanticsLabel;
  final Widget? leading;

  /// Null disables the row: name, mark and action all mute to `--mu`.
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final enabled = onTap != null;
    final ink = enabled ? AtColors.ink : AtColors.mu;
    final leading = this.leading;
    return Semantics(
      button: true,
      label: semanticsLabel,
      onTap: onTap,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 60),
          padding: const EdgeInsets.symmetric(vertical: 8),
          decoration: const BoxDecoration(
            border: Border(bottom: BorderSide(color: AtColors.line)),
          ),
          child: Row(
            children: [
              if (leading != null) ...[
                SizedBox(width: 24, child: Center(child: leading)),
                const SizedBox(width: AtSpace.space3),
              ],
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AtText.ui.copyWith(fontSize: 17, color: ink),
                    ),
                    const SizedBox(height: 2),
                    Lbl(detail),
                  ],
                ),
              ),
              const SizedBox(width: AtSpace.space3),
              ExcludeSemantics(child: Lbl(action, color: ink)),
            ],
          ),
        ),
      ),
    );
  }
}

/// A note under the list: ink mono, never orange or yellow.
class MenuNote extends StatelessWidget {
  const MenuNote(this.text, {this.alert = false, this.ring = false, super.key});

  final String text;

  /// The failure note is the one a screen reader should announce.
  final bool alert;
  final bool ring;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 14),
        child: Row(
          children: [
            if (ring) ...[
              const StatusDot(hollow: true),
              const SizedBox(width: 6),
            ],
            Flexible(
              child: Semantics(
                liveRegion: alert,
                child: Text(text, style: AtText.label.copyWith(color: AtColors.ink)),
              ),
            ),
          ],
        ),
      );
}

/// A state change in place: the other level arrives out of a 2px blur.
class BlurIn extends StatelessWidget {
  const BlurIn({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: const Duration(milliseconds: 200),
      curve: AtMotion.easeOut,
      builder: (context, t, child) {
        final content = t >= 1
            ? child!
            : ImageFiltered(
                imageFilter: ImageFilter.blur(sigmaX: 2 * (1 - t), sigmaY: 2 * (1 - t)),
                child: child,
              );
        return Opacity(opacity: t, child: content);
      },
      child: child,
    );
  }
}
