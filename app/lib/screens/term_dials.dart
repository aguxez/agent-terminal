/// The term dials (decision CL): three keys under the words a new goal is sent
/// with. A tap turns one to its next value; holding it, or ArrowUp, lists every
/// value above those words.
library;

import 'dart:async';
import 'dart:ui' show ImageFilter;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../design/glass.dart';
import '../design/style.dart';
import '../design/tokens.dart';
import '../state/goal_terms.dart';
import '../state/term_dials.dart';
import '../design/focus_ring.dart';

/// Key it by workspace, so one workspace's open list and turning words don't
/// carry into another's.
class TermDials extends StatefulWidget {
  const TermDials({
    required this.choice,
    required this.remembered,
    required this.onChanged,
    required this.box,
    this.gap = AtSpace.spaceHalf,
    super.key,
  });

  /// What the next goal is sent with.
  final TermsChoice choice;

  /// What this workspace last sent; a key that differs carries an ink corner.
  final TermsChoice remembered;
  final ValueChanged<TermsChoice> onChanged;

  /// The words the dials sit under; the held list rises above them.
  final Widget box;

  /// Between the words and the keys: a box's keys sit on its lower edge.
  final double gap;

  @override
  State<TermDials> createState() => _TermDialsState();
}

class _TermDialsState extends State<TermDials> with SingleTickerProviderStateMixin {
  late final _rise = AnimationController(vsync: this, duration: AtMotion.tEnter, reverseDuration: AtMotion.tExit)
    ..addStatusListener((status) {
      if (status == AnimationStatus.dismissed && _open == null) setState(() => _listed = null);
    });
  late final _risen = CurvedAnimation(parent: _rise, curve: AtMotion.easeOut, reverseCurve: AtMotion.reverseEaseOut);
  final _keys = {for (final group in dialGroups) group: FocusNode(debugLabel: dialKey(group))};
  /// One per value for good, so a keyboard keeps its place as the check moves.
  final _picks = <(TermGroup, String), FocusNode>{};
  bool _focusInList = false;

  /// The key whose list is open.
  TermGroup? _open;

  /// The key whose list is drawn, which outlasts [_open] while it leaves.
  TermGroup? _listed;

  /// The key a hand last turned; only its new value comes in.
  TermGroup? _turned;

  @override
  void dispose() {
    _risen.dispose();
    _rise.dispose();
    for (final node in _keys.values) {
      node.dispose();
    }
    for (final node in _picks.values) {
      node.dispose();
    }
    super.dispose();
  }

  void _show(TermGroup? group) {
    final still = MediaQuery.disableAnimationsOf(context);
    setState(() {
      _open = group;
      if (group != null) _listed = group;
    });
    if (group != null) {
      still ? _rise.value = 1 : unawaited(_rise.forward());
    } else if (still) {
      _rise.value = 0;
      setState(() => _listed = null);
    } else {
      unawaited(_rise.reverse());
    }
  }

  /// Shuts the list; a keyboard that was in it lands back on its key.
  void _dismiss() {
    final from = _open;
    if (from == null) return;
    final within = _keys.values.any((node) => node.hasFocus) || _focusInList;
    _show(null);
    if (within) _keys[from]?.requestFocus();
  }

  FocusNode _pickNode(TermGroup group, String value) =>
      _picks.putIfAbsent((group, value), () => FocusNode(debugLabel: '${group.name} $value'));

  void _tap(TermGroup group) {
    if (_open != null) {
      _open == group ? _show(null) : _show(group);
      return;
    }
    _turned = group;
    widget.onChanged(turnDial(widget.choice, group));
  }

  void _hold(TermGroup group) {
    unawaited(HapticFeedback.selectionClick());
    _show(group);
  }

  void _keyboardOpen(TermGroup group) {
    _show(group);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _pickNode(group, widget.choice.valueOf(group)).requestFocus();
    });
  }

  void _pick(TermGroup group, String value) {
    _turned = group;
    final next = pickDial(widget.choice, group, value);
    if (next != widget.choice) widget.onChanged(next);
    // A check-back time brings its own question, so that list stays.
    if (group != TermGroup.back || next.backMinutes == null) _dismiss();
  }

  @override
  Widget build(BuildContext context) {
    final listed = _listed;
    return PopScope(
      canPop: _open == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _dismiss();
      },
      child: CallbackShortcuts(
        bindings: {if (_open != null) const SingleActivator(LogicalKeyboardKey.escape): _dismiss},
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (listed != null) _list(context, listed),
            const SizedBox(height: AtSpace.space2),
            widget.box,
            SizedBox(height: widget.gap),
            Semantics(
              container: true,
              explicitChildNodes: true,
              label: 'Terms for this goal',
              child: IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (i, group) in dialGroups.indexed) ...[
                      if (i > 0) const SizedBox(width: AtSpace.spaceHalf),
                      Expanded(
                        child: _Dial(
                          key: ValueKey('dial ${group.name}'),
                          group: group,
                          option: dialOption(widget.choice, group),
                          changed: dialChanged(widget.choice, widget.remembered, group),
                          expanded: _open == group,
                          turns: _turned == group,
                          focusNode: _keys[group]!,
                          onTap: () => _tap(group),
                          onHold: () => _hold(group),
                          onArrowUp: () => _keyboardOpen(group),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _list(BuildContext context, TermGroup key) {
    final room = MediaQuery.sizeOf(context).height - MediaQuery.viewInsetsOf(context).bottom;
    // The middle of the key's own third of the row.
    final from = Alignment((dialGroups.indexOf(key) - 1) * 2 / 3, 1);
    final list = Padding(
      padding: const EdgeInsets.only(bottom: AtSpace.space1),
      child: AtM3eSurface(
        borderRadius: AtGlassRadii.menu,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: room * 0.5),
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final group in dialLists(widget.choice, key)) _group(group),
                if (key == TermGroup.access) const _HardLines(),
              ],
            ),
          ),
        ),
      ),
    );
    return Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onFocusChange: (within) => _focusInList = within,
      child: IgnorePointer(
        ignoring: _open == null,
        child: ExcludeFocus(
          excluding: _open == null,
          child: AnimatedBuilder(
            animation: _risen,
            builder: (_, child) => ClipRect(
              child: Align(
                alignment: Alignment.topCenter,
                heightFactor: _risen.value,
                child: Opacity(
                  opacity: _risen.value,
                  child: Transform.scale(scale: 0.96 + 0.04 * _risen.value, alignment: from, child: child),
                ),
              ),
            ),
            child: list,
          ),
        ),
      ),
    );
  }

  Widget _group(TermGroup group) => Semantics(
        container: true,
        explicitChildNodes: true,
        label: dialTitle(group),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.all(AtSpace.space1),
              child: ExcludeSemantics(child: Lbl('// ${dialTitle(group)}')),
            ),
            for (final option in dialOptions(group))
              _Pick(
                key: ValueKey('pick ${group.name} ${option.value}'),
                phrase: option.phrase,
                checked: widget.choice.valueOf(group) == option.value,
                focusNode: _pickNode(group, option.value),
                onTap: () => _pick(group, option.value),
              ),
          ],
        ),
      );
}

class _Dial extends StatefulWidget {
  const _Dial({
    required this.group,
    required this.option,
    required this.changed,
    required this.expanded,
    required this.turns,
    required this.focusNode,
    required this.onTap,
    required this.onHold,
    required this.onArrowUp,
    super.key,
  });

  final TermGroup group;
  final DialOption option;
  final bool changed;
  final bool expanded;
  final bool turns;
  final FocusNode focusNode;
  final VoidCallback onTap;
  final VoidCallback onHold;
  final VoidCallback onArrowUp;

  @override
  State<_Dial> createState() => _DialState();
}

class _DialState extends State<_Dial> with SingleTickerProviderStateMixin, PressDip<_Dial> {
  /// The line along the key's foot, as long as the hold has lasted.
  late final _line = AnimationController(vsync: this);

  @override
  void dispose() {
    _line.dispose();
    super.dispose();
  }

  void _fill() {
    if (MediaQuery.disableAnimationsOf(context)) {
      _line.value = 1;
    } else {
      unawaited(_line.animateTo(1, duration: AtMotion.tHold));
    }
  }

  void _drop() {
    if (!mounted) return;
    if (MediaQuery.disableAnimationsOf(context)) {
      _line.value = 0;
    } else {
      unawaited(_line.animateBack(0, duration: AtMotion.tPress, curve: AtMotion.easeOut));
    }
  }

  @override
  Widget build(BuildContext context) {
    final ground = widget.expanded ? AtColors.ink : AtGlassTokens.tonalWell();
    final still = MediaQuery.disableAnimationsOf(context);
    final radius = BorderRadius.circular(AtGlassRadii.control);
    final face = ClipRRect(
      borderRadius: radius,
      child: AnimatedContainer(
        duration: still ? Duration.zero : AtMotion.tFade,
        curve: Curves.ease,
        decoration: BoxDecoration(
          color: ground,
          borderRadius: radius,
        ),
        foregroundDecoration: BoxDecoration(
          borderRadius: radius,
          border: Border.all(color: widget.expanded ? AtColors.ink : AtGlassTokens.border()),
        ),
        constraints: const BoxConstraints(minHeight: AtSizes.btnH),
      child: Stack(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: AtSpace.space1),
            child: SizedBox(
              width: double.infinity,
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Lbl(dialKey(widget.group), color: widget.expanded ? AtColors.muInv : AtColors.mu),
                  const SizedBox(height: AtSpace.spaceHalf),
                  _Turn(
                    key: ValueKey(widget.option.short),
                    play: widget.turns && !still,
                    child: Text(
                      widget.option.short,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: AtText.small.copyWith(
                        height: AtType.leadingUi,
                        color: widget.expanded ? AtColors.bg : AtColors.ink,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          if (widget.changed)
            Positioned(
              top: 0,
              right: 0,
              child: CustomPaint(key: const ValueKey('changed'), size: const Size.square(8), painter: _Corner(AtColors.ink)),
            ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: 2,
            child: AnimatedBuilder(
              animation: _line,
              builder: (_, ink) => Transform.scale(
                key: const ValueKey('hold line'),
                alignment: Alignment.centerLeft,
                scaleX: _line.value,
                scaleY: 1,
                child: ink,
              ),
              child: SizedBox.expand(child: ColoredBox(color: AtColors.ink)),
            ),
          ),
        ],
      ),
      ),
    );
    return Semantics(
      container: true,
      button: true,
      expanded: widget.expanded,
      label: '${dialTitle(widget.group)}: ${widget.option.phrase}. Tap for the next, hold for all',
      onTap: widget.onTap,
      onLongPress: widget.onHold,
      excludeSemantics: true,
      child: FocusRing(
        focusNode: widget.focusNode,
        onActivate: widget.onTap,
        onKey: {
          LogicalKeyboardKey.arrowUp: widget.onArrowUp,
          LogicalKeyboardKey.contextMenu: widget.onArrowUp,
        },
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          gestures: {
            TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
              TapGestureRecognizer.new,
              (tap) => tap
                ..onTapDown = ((_) => pressDown())
                ..onTapUp = ((_) => pressUp())
                ..onTapCancel = pressCancel
                ..onTap = widget.onTap,
            ),
            LongPressGestureRecognizer: GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
              () => LongPressGestureRecognizer(duration: AtMotion.tHold),
              (hold) => hold
                ..onLongPressDown = ((_) => _fill())
                ..onLongPressCancel = _drop
                ..onLongPress = () {
                  _drop();
                  widget.onHold();
                },
            ),
          },
          child: dipped(face),
        ),
      ),
    );
  }
}

/// A value that changed turns over in place: the new word comes up 4px out of
/// a 2px blur.
class _Turn extends StatelessWidget {
  const _Turn({required this.child, required this.play, super.key});

  final Widget child;
  final bool play;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
        tween: Tween(begin: play ? 1 : 0, end: 0),
        duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : AtMotion.tFade,
        curve: AtMotion.easeOut,
        builder: (_, away, child) => Transform.translate(
          offset: Offset(0, 4 * away),
          child: ImageFiltered(
            enabled: away > 0,
            imageFilter: ImageFilter.blur(sigmaX: 2 * away, sigmaY: 2 * away),
            child: Opacity(opacity: 1 - away, child: child),
          ),
        ),
        child: child,
      );
}

class _Corner extends CustomPainter {
  _Corner(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) => canvas.drawPath(
        Path()
          ..moveTo(0, 0)
          ..lineTo(size.width, 0)
          ..lineTo(size.width, size.height)
          ..close(),
        Paint()..color = color,
      );

  @override
  bool shouldRepaint(_Corner old) => old.color != color;
}

class _Pick extends StatelessWidget {
  const _Pick({required this.phrase, required this.checked, required this.onTap, required this.focusNode, super.key});

  final String phrase;
  final bool checked;
  final VoidCallback onTap;
  final FocusNode focusNode;

  @override
  Widget build(BuildContext context) => Semantics(
        container: true,
        button: true,
        inMutuallyExclusiveGroup: true,
        checked: checked,
        label: phrase,
        onTap: onTap,
        excludeSemantics: true,
        child: FocusRing(
          focusNode: focusNode,
          onActivate: onTap,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true,
            onTap: onTap,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: AtSizes.hit),
              child: Padding(
                padding: const EdgeInsets.all(AtSpace.space1),
                child: Row(
                  children: [
                    SizedBox(
                      width: 16,
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: Container(
                          key: checked ? const ValueKey('checked') : null,
                          width: AtSizes.dot,
                          height: AtSizes.dot,
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: checked ? AtColors.ink : null,
                            border: checked ? null : Border.all(color: AtColors.mu),
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: AtSpace.space2),
                    Expanded(child: Text(phrase, style: AtText.ui)),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
}

class _HardLines extends StatelessWidget {
  const _HardLines();

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: AtSpace.space1, vertical: AtSpace.space2),
        child: Text.rich(
          TextSpan(children: [
            TextSpan(text: 'always stops:', style: TextStyle(color: AtColors.ink, fontWeight: FontWeight.w500)),
            TextSpan(text: ' ${hardLines.join(' · ')}'),
          ]),
          style: AtText.label.copyWith(height: AtType.leadingMono),
        ),
      );
}
