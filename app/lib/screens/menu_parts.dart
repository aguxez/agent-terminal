/// What the menus and the agent peek share: rows, notes, and the blur that
/// carries one level of a menu into the next.
library;

import 'dart:ui' show ImageFilter;

import 'package:material_ui/material_ui.dart';

import '../design/glass.dart';
import '../design/style.dart';
import '../design/tokens.dart';

/// The list: detached M3E Expressive 14px pill rows with subtle spacing.
class MenuRows extends StatelessWidget {
  const MenuRows({required this.children, super.key});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < children.length; i++) ...[
              if (i > 0) const SizedBox(height: 6),
              children[i],
            ],
          ],
        ),
      );
}

class MenuRow extends StatelessWidget {
  const MenuRow({
    required this.name,
    this.detail,
    required this.action,
    required this.semanticsLabel,
    this.leading,
    this.trailing,
    this.onTap,
    this.toggled,
    super.key,
  });

  final String name;
  final String? detail;

  /// `›` to go deeper, `start` to do it; `starting …` while the host works.
  final String action;
  final String semanticsLabel;
  final Widget? leading;

  /// In [action]'s place: a row whose right side is a mark and a word, not a
  /// verb (the Channel row's count).
  final Widget? trailing;

  /// Null disables the row: name, mark and action all mute to `--mu`.
  final VoidCallback? onTap;

  /// A switch row: Settings' switch in [action]'s place, [onTap] flips it.
  final bool? toggled;

  @override
  Widget build(BuildContext context) {
    final onTap = this.onTap;
    final ink = onTap != null ? AtColors.ink : AtColors.mu;
    final leading = this.leading;
    final toggled = this.toggled;
    return Semantics(
      button: toggled == null,
      toggled: toggled,
      label: semanticsLabel,
      onTap: onTap,
      child: Pressable(
        onTap: onTap,
        child: Container(
          constraints: const BoxConstraints(minHeight: 60),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(
            color: AtGlassTokens.tonalWell(),
            borderRadius: BorderRadius.circular(AtGlassRadii.control),
            border: Border.all(color: AtGlassTokens.border()),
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
                    if (detail case final subtitle?) ...[
                      const SizedBox(height: 2),
                      Lbl(subtitle),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: AtSpace.space3),
              ExcludeFocus(child: ExcludeSemantics(
                child: trailing ??
                    (toggled == null || onTap == null
                        ? Lbl(action, color: ink)
                        : AtSwitch(label: name, value: toggled, onChanged: (_) => onTap())),
              )),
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
              const StatusDot(hollow: true, ringWidth: 2),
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

/// A confirm level's way back: the chevron, then what the level is about.
class MenuBack extends StatelessWidget {
  const MenuBack({required this.label, required this.onTap, this.title, this.muted = false, super.key});

  /// What a screen reader calls the chevron.
  final String label;

  /// Null while the level must stay: the chevron does nothing.
  final VoidCallback? onTap;
  final String? title;

  /// Drawn in the muted ink while the action it confirms is in flight.
  final bool muted;

  @override
  Widget build(BuildContext context) => Row(children: [
        Semantics(
          button: true,
          label: label,
          child: Pressable(
            onTap: onTap,
            child: SizedBox(
              width: AtSizes.hit,
              height: AtSizes.hit,
              child: Center(child: Glyph(GlyphShape.back, size: 18, color: muted ? AtColors.mu : AtColors.ink)),
            ),
          ),
        ),
        if (title case final title?) Expanded(child: Lbl(title, maxLines: 1)),
      ]);
}

/// Words that change under you: the old leave into a 2px blur and only then do
/// the new come out of it. First drawn, they are simply there.
class BlurSwap extends StatelessWidget {
  const BlurSwap({required this.child, super.key});

  /// Keyed by what it says.
  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedSwitcher(
        duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : AtMotion.tFade,
        switchInCurve: const Interval(0.5, 1, curve: AtMotion.easeOut),
        switchOutCurve: const Interval(0.5, 1),
        layoutBuilder: (current, previous) => Stack(alignment: Alignment.centerLeft, children: [...previous, ?current]),
        transitionBuilder: (child, shown) => AnimatedBuilder(
          key: ValueKey(child.key),
          animation: shown,
          builder: (context, child) {
            final away = 1 - shown.value;
            return Opacity(
              opacity: shown.value,
              child: ImageFiltered(
                enabled: away > 0 && away < 1,
                imageFilter: ImageFilter.blur(sigmaX: 2 * away, sigmaY: 2 * away),
                child: child,
              ),
            );
          },
          child: child,
        ),
        child: child,
      );
}

/// A state change in place: the other level arrives out of a 2px blur. What a
/// screen or sheet still coming in already holds arrives with it, plain.
class BlurIn extends StatefulWidget {
  const BlurIn({required this.child, super.key});

  final Widget child;

  @override
  State<BlurIn> createState() => _BlurInState();
}

class _BlurInState extends State<BlurIn> {
  bool? _opening;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _opening ??= ModalRoute.of(context)?.animation?.status == AnimationStatus.forward;
  }

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return widget.child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: _opening == true ? 1 : 0, end: 1),
      duration: AtMotion.tFade,
      curve: AtMotion.easeOut,
      builder: (context, t, child) => Opacity(
        opacity: t,
        child: ImageFiltered(
          enabled: t < 1,
          imageFilter: ImageFilter.blur(sigmaX: 2 * (1 - t), sigmaY: 2 * (1 - t)),
          child: child,
        ),
      ),
      child: widget.child,
    );
  }
}

/// A boxed text field as the menu forms draw it: tile fill, ink edge while focused or invalid.
class MenuField extends StatelessWidget {
  const MenuField({
    required this.controller,
    required this.focus,
    required this.label,
    required this.enabled,
    required this.action,
    required this.onSubmitted,
    this.hint,
    this.mono = false,
    this.invalid = false,
    super.key,
  });

  final TextEditingController controller;
  final FocusNode focus;
  final String label;
  final String? hint;
  final bool mono;
  final bool enabled;
  final bool invalid;
  final TextInputAction action;
  final VoidCallback onSubmitted;

  @override
  Widget build(BuildContext context) {
    final style = (mono ? AtText.mono : AtText.body).copyWith(
      fontSize: 16,
      color: enabled ? AtColors.ink : AtColors.mu,
    );
    return ListenableBuilder(
      listenable: focus,
      builder: (context, child) {
        final strong = focus.hasFocus || invalid;
        return Container(
          constraints: const BoxConstraints(minHeight: 48),
          alignment: Alignment.centerLeft,
          decoration: BoxDecoration(
            color: AtGlassTokens.tonalWell(),
            borderRadius: BorderRadius.circular(AtGlassRadii.control),
            border: Border.all(color: strong ? AtColors.ink : AtGlassTokens.border(), width: strong ? 1.5 : 1),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
          child: child,
        );
      },
      child: Semantics(
        label: label,
        textField: true,
        child: TextField(
          controller: controller,
          focusNode: focus,
          enabled: enabled,
          autocorrect: false,
          enableSuggestions: false,
          keyboardType: mono ? TextInputType.url : TextInputType.text,
          textCapitalization: TextCapitalization.none,
          textInputAction: action,
          onSubmitted: (_) => onSubmitted(),
          style: style,
          cursorColor: AtColors.ink,
          cursorWidth: 1.5,
          cursorRadius: Radius.zero,
          decoration: InputDecoration.collapsed(
            hintText: hint,
            hintStyle: style.copyWith(color: AtColors.dim),
          ),
        ),
      ),
    );
  }
}
