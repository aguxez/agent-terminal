/// The goal's terms as one sentence above the channel's box (decision BX):
/// each underlined phrase is a word you change in place from a small card,
/// and holding the access phrase shows what always stops.
library;

import 'dart:async';

import 'dart:ui' show ImageFilter;

import 'package:flutter/semantics.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/goal_terms.dart';

class TermsLine extends StatelessWidget {
  const TermsLine({super.key, required this.choice, required this.onChanged, this.now});

  final TermsChoice choice;
  final ValueChanged<TermsChoice> onChanged;

  /// The clock the check-back reads from; the wall clock when null.
  final DateTime? now;

  @override
  Widget build(BuildContext context) {
    final at = now ?? DateTime.now();
    Widget term(TermGroup group) => _Term(
          key: ValueKey('term ${group.name}'),
          group: group,
          choice: choice,
          now: at,
          onChanged: onChanged,
        );
    final sep = Text(' · ', style: TextStyle(color: AtColors.dim));
    return Semantics(
      container: true,
      label: 'Terms for this goal',
      child: Padding(
        padding: const EdgeInsets.only(left: 2, right: 2, bottom: 2),
        child: DefaultTextStyle(
          style: AtText.mono.copyWith(color: AtColors.mu, height: 2),
          child: Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              term(TermGroup.done),
              sep,
              term(TermGroup.access),
              sep,
              term(TermGroup.back),
              const Text(' '),
              term(TermGroup.ask),
            ],
          ),
        ),
      ),
    );
  }
}

/// One phrase: a tap opens its choices, and the access phrase held past
/// `--t-hold` shows the hard lines until the finger lifts.
class _Term extends StatefulWidget {
  const _Term({super.key, required this.group, required this.choice, required this.now, required this.onChanged});

  final TermGroup group;
  final TermsChoice choice;
  final DateTime now;
  final ValueChanged<TermsChoice> onChanged;

  @override
  State<_Term> createState() => _TermState();
}

class _TermState extends State<_Term> {
  bool _open = false;
  bool _holding = false;
  Timer? _hold;
  OverlayEntry? _peek;

  /// Whether the phrase has changed since the line first showed it.
  bool _changed = false;

  bool get _peeks => widget.group == TermGroup.access;

  @override
  void didUpdateWidget(_Term old) {
    super.didUpdateWidget(old);
    if (termOption(old.choice, old.group, old.now).phrase != termOption(widget.choice, widget.group, widget.now).phrase) {
      _changed = true;
    }
  }

  @override
  void dispose() {
    _hold?.cancel();
    _peek?.remove();
    super.dispose();
  }

  Future<void> _pick() async {
    final box = context.findRenderObject();
    if (box is! RenderBox) return;
    final anchor = box.localToGlobal(Offset.zero) & box.size;
    setState(() => _open = true);
    final picked = await Navigator.of(context).push<String>(
      _CardRoute(anchor: anchor, builder: (_) => _Choices(group: widget.group, choice: widget.choice, now: widget.now)),
    );
    if (!mounted) return;
    setState(() => _open = false);
    if (picked != null) {
      final next = widget.choice.withValue(widget.group, picked);
      if (next != widget.choice) {
        widget.onChanged(next);
        SemanticsService.sendAnnouncement(
          View.of(context),
          '${termTitle(widget.group).split(' · ').first}: ${termOption(next, widget.group, widget.now).phrase}',
          Directionality.of(context),
        );
      }
    }
  }

  void _down(PointerDownEvent event) {
    if (!_peeks) return;
    _from = event.position;
    _hold = Timer(AtMotion.tPress, () {
      if (mounted) setState(() => _holding = true);
      _hold = Timer(AtMotion.tHold - AtMotion.tPress, _showPeek);
    });
  }

  Offset? _from;

  void _move(PointerMoveEvent event) {
    final from = _from;
    if (from != null && _peek == null && (event.position - from).distance > 8) _cancel();
  }

  void _cancel() {
    _hold?.cancel();
    _hold = null;
    _from = null;
    _peek?.remove();
    _peek = null;
    if (mounted && _holding) setState(() => _holding = false);
  }

  void _showPeek() {
    final box = context.findRenderObject();
    if (box is! RenderBox || !mounted) return;
    final anchor = box.localToGlobal(Offset.zero) & box.size;
    final lines = widget.choice.access == Access.ask ? const <String>[] : hardLinesFor(widget.choice.access);
    _peek = OverlayEntry(
      builder: (_) => _Placed(
        anchor: anchor,
        child: _Card(
          semanticsLabel: lines.isEmpty ? 'every command asks first' : 'always a stop: ${lines.join(', ')}',
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
              child: Lbl(lines.isEmpty ? '// every command asks first' : '// always a stop'),
            ),
            for (final line in lines)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text.rich(
                  TextSpan(children: [
                    TextSpan(text: '× ', style: TextStyle(color: AtColors.mu)),
                    TextSpan(text: line),
                  ]),
                  style: AtText.mono.copyWith(color: AtColors.ink, height: 1.7),
                ),
              ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
    Overlay.of(context).insert(_peek!);
    unawaited(HapticFeedback.selectionClick());
  }

  @override
  Widget build(BuildContext context) {
    final option = termOption(widget.choice, widget.group, widget.now);
    final lit = _open || _holding || _peek != null;
    return Semantics(
      button: true,
      label: '${termTitle(widget.group).split(' · ').first}: ${option.phrase}. Change',
      excludeSemantics: true,
      child: Listener(
        onPointerDown: _down,
        onPointerMove: _move,
        onPointerUp: (_) {
          final peeked = _peek != null;
          _cancel();
          if (!peeked) unawaited(_pick());
        },
        onPointerCancel: (_) => _cancel(),
        behavior: HitTestBehavior.opaque,
        child: Padding(
          // A 44px target that takes no room in the sentence's line.
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: AnimatedContainer(
            duration: _holding ? AtMotion.tHold - AtMotion.tPress : AtMotion.tExit,
            curve: _holding ? Curves.linear : AtMotion.easeOut,
            color: lit ? AtColors.line : AtColors.line.withValues(alpha: 0),
            child: BlurInWord(
              key: ValueKey(option.phrase),
              play: _changed,
              child: Text(
                option.phrase,
                style: TextStyle(
                  color: AtColors.ink,
                  decoration: TextDecoration.underline,
                  decorationColor: lit ? AtColors.ink : AtColors.mu,
                  decorationThickness: 1,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A changed word comes in out of a 2px blur, as a changed state word does.
class BlurInWord extends StatelessWidget {
  const BlurInWord({super.key, required this.child, this.play = true});

  final Widget child;

  /// False for the word a line first shows, which is no change.
  final bool play;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: play ? 1 : 0, end: 0),
      duration: AtMotion.tFade,
      curve: AtMotion.easeOut,
      builder: (_, blur, child) => ImageFiltered(
        enabled: blur > 0,
        imageFilter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
        child: Opacity(opacity: 1 - blur * 0.4, child: child),
      ),
      child: child,
    );
  }
}

/// A group's choices: a small paper card that grows out of the word tapped.
class _Choices extends StatelessWidget {
  const _Choices({required this.group, required this.choice, required this.now});

  final TermGroup group;
  final TermsChoice choice;
  final DateTime now;

  @override
  Widget build(BuildContext context) {
    final held = choice.valueOf(group);
    final back = switch (choice.backMinutes) {
      final minutes? => clockOf(now.add(Duration(minutes: minutes))),
      null => null,
    };
    final options = termOptions(group, now: now, back: back);
    final title = termTitle(group);
    return _Card(
      semanticsLabel: title.split(' · ').first,
      children: [
        Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 4), child: Lbl('// $title')),
        for (final option in options)
          Semantics(
            button: true,
            selected: option.value == held,
            label: '${option.phrase}, ${option.detail}',
            excludeSemantics: true,
            child: Pressable(
              onTap: () => Navigator.of(context).pop(option.value),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(option.phrase, style: AtText.ui.copyWith(color: AtColors.ink, height: 1.3)),
                            const SizedBox(height: 2),
                            Text(option.detail, style: AtText.label.copyWith(height: 1.4)),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      SizedBox(
                        width: 20,
                        child: option.value == held
                            ? Glyph(GlyphShape.check, size: 18, color: AtColors.ink)
                            : null,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        if (group == TermGroup.access && choice.access != Access.ask)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
            child: Text(
              'always a stop: ${hardLinesFor(choice.access).join(' · ')}',
              style: AtText.label.copyWith(height: 1.5),
            ),
          ),
      ],
    );
  }
}

class _Card extends StatelessWidget {
  const _Card({required this.children, required this.semanticsLabel});

  final List<Widget> children;
  final String semanticsLabel;

  @override
  Widget build(BuildContext context) => Semantics(
        container: true,
        label: semanticsLabel,
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 6),
          decoration: BoxDecoration(
            color: AtColors.paper,
            boxShadow: [
              BoxShadow(color: AtColors.line, spreadRadius: 1),
              BoxShadow(color: Color(0x14141414), blurRadius: 24, offset: Offset(0, 8)),
            ],
          ),
          child: Material(
            type: MaterialType.transparency,
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
          ),
        ),
      );
}

/// A card above [anchor] (below it when there is no room), 12px from the
/// screen's edges, at most 320 wide.
class _Placed extends StatelessWidget {
  const _Placed({required this.anchor, required this.child, this.grow});

  final Rect anchor;
  final Widget child;

  /// The card's open, 0 to 1, when it grows out of the word.
  final Animation<double>? grow;

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final width = (size.width - 24).clamp(0.0, 320.0);
    final left = (anchor.left - 16).clamp(12.0, size.width - width - 12);
    final above = anchor.top > size.height / 3;
    final origin = Alignment(((anchor.center.dx - left) / width * 2 - 1).clamp(-1.0, 1.0), above ? 1 : -1);
    Widget card = SizedBox(width: width, child: child);
    if (grow case final grow?) {
      card = FadeTransition(
        opacity: grow,
        child: ScaleTransition(scale: Tween(begin: 0.96, end: 1.0).animate(grow), alignment: origin, child: card),
      );
    }
    return Stack(
      children: [
        Positioned(
          left: left,
          top: above ? null : anchor.bottom + 10,
          bottom: above ? size.height - anchor.top + 10 : null,
          child: card,
        ),
      ],
    );
  }
}

/// The choices over the screen: a tap outside closes them unchanged.
class _CardRoute extends PopupRoute<String> {
  _CardRoute({required this.anchor, required this.builder});

  final Rect anchor;
  final WidgetBuilder builder;

  @override
  Color? get barrierColor => null;

  @override
  bool get barrierDismissible => true;

  @override
  String get barrierLabel => 'Close';

  @override
  Duration get transitionDuration => AtMotion.tFade;

  @override
  Duration get reverseTransitionDuration => AtMotion.tFade * 0.7;

  CurvedAnimation? _grow;

  @override
  void dispose() {
    _grow?.dispose();
    super.dispose();
  }

  @override
  Widget buildPage(BuildContext context, Animation<double> animation, Animation<double> secondaryAnimation) {
    final grow = MediaQuery.disableAnimationsOf(context)
        ? const AlwaysStoppedAnimation(1.0)
        : _grow ??= CurvedAnimation(parent: animation, curve: AtMotion.easeOut, reverseCurve: AtMotion.reverseEaseOut);
    return _Placed(anchor: anchor, grow: grow, child: builder(context));
  }
}

/// The terms a goal was sent with, short, under your message: mono, muted,
/// right-aligned as your message is.
class TermsCaption extends StatelessWidget {
  const TermsCaption({super.key, required this.terms});

  final GoalTerms terms;

  @override
  Widget build(BuildContext context) {
    final words = termsCaption(terms);
    return Semantics(
      label: 'Terms: $words',
      excludeSemantics: true,
      child: Align(
        alignment: Alignment.centerRight,
        child: Padding(
          padding: const EdgeInsets.only(top: AtSpace.space1),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: (MediaQuery.sizeOf(context).width * 0.78).clamp(0.0, AtSizes.msgYouMax)),
            child: Text(words, textAlign: TextAlign.right, style: AtText.label),
          ),
        ),
      ),
    );
  }
}
