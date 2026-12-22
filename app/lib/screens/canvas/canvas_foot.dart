/// What sits under the canvas, and under the agent list that stands in for one
/// (Open Design `explorations/beyond-chat/canvas.html`).
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../design/focus_ring.dart';
import '../../design/glass.dart';
import '../../design/style.dart';
import '../../design/tokens.dart';
import '../../state/canvas_acts.dart';
import '../../state/canvas_model.dart';
import '../composer.dart';
import 'canvas_desk.dart';
import 'canvas_over.dart' show CanvasRefused;

/// A control said in mono, at least 44px tall.
class TextKey extends StatelessWidget {
  const TextKey(
    this.word, {
    required this.onTap,
    this.label,
    this.padding = AtSpace.space3,
    this.ink = false,
    this.color,
    this.focusNode,
    super.key,
  });

  final String word;
  final VoidCallback? onTap;

  /// What a screen reader says, where [word] alone is too little.
  final String? label;
  final double padding;
  final bool ink;

  /// In place of [ink]'s two, where the key sits on another ground.
  final Color? color;
  final FocusNode? focusNode;

  @override
  Widget build(BuildContext context) => Semantics(
        container: true,
        button: true,
        enabled: onTap != null,
        label: label ?? word,
        excludeSemantics: true,
        onTap: onTap,
        child: FocusRing(
          onActivate: onTap,
          focusNode: focusNode,
          child: Pressable(
            onTap: onTap,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: AtSizes.hit, minHeight: AtSizes.hit),
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: padding),
                child: Center(
                  widthFactor: 1,
                  heightFactor: 1,
                  child: Text(word, maxLines: 1, style: AtText.mono.copyWith(color: color ?? (ink ? AtColors.ink : AtColors.mu))),
                ),
              ),
            ),
          ),
        ),
      );
}

/// What sits under the canvas, only while notes are gathered: how many, and
/// what they can become.
class CanvasFoot extends StatelessWidget {
  const CanvasFoot({required this.desk, required this.onAddToGoal, super.key});

  final CanvasDesk desk;
  final VoidCallback onAddToGoal;

  @override
  Widget build(BuildContext context) {
    final count = desk.gathered.length;
    final bar = AtGlass(
      borderRadius: AtGlassRadii.chrome,
      strong: true,
      padding: const EdgeInsets.fromLTRB(AtSpace.space4, AtSpace.space3, AtSpace.space4, AtSpace.space3),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // The count and its keys share a line; where they cannot, the keys go
          // under it, and onto more lines at large text, none of them cut.
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Semantics(
                liveRegion: true,
                child: Text('$count gathered', maxLines: 1, overflow: TextOverflow.ellipsis, style: AtText.ui),
              ),
              Wrap(
                spacing: AtSpace.space1,
                children: [
                  if (desk.thoughtMore case final more?)
                    TextKey(
                      'all ${more.count}',
                      label: 'Gather all ${more.count} notes',
                      onTap: desk.gatherThoughtAll,
                      color: AtColors.accText,
                      padding: 6,
                    ),
                  TextKey('add to goal…', onTap: desk.aside.homes.isEmpty ? null : onAddToGoal, ink: true, padding: 6),
                  TextKey('discard', onTap: desk.discard, ink: true, padding: 6),
                  TextKey('clear', onTap: desk.clear, ink: true, padding: 6),
                ],
              ),
            ],
          ),
          const SizedBox(height: AtSpace.space2),
          ButtonPair(
            first: AtButton(
              label: 'Think it through',
              look: ButtonLook.ghost,
              small: true,
              onPressed: desk.picked.any((card) => card.note != null) ? desk.think : null,
            ),
            second: AtButton(label: 'Make a goal', small: true, onPressed: desk.makeGoal),
          ),
        ],
      ),
    );
    return _GlassBarEntrance(child: bar);
  }
}

/// What sits under the canvas while one or more goals are selected: count,
/// clear, and the Link/Unlink button once at least two goals are picked.
class GoalSelectFoot extends StatelessWidget {
  const GoalSelectFoot({required this.desk, required this.model, super.key});

  final CanvasDesk desk;
  final CanvasModel model;

  @override
  Widget build(BuildContext context) {
    final ids = [for (final goal in model.goals) if (desk.selectedGoals.contains(goal.id)) goal.id];
    final count = ids.length;
    var allLinked = count >= 2;
    if (allLinked) {
      for (var i = 0; i < ids.length && allLinked; i++) {
        for (var j = i + 1; j < ids.length; j++) {
          if (!model.areLinked(ids[i], ids[j])) {
            allLinked = false;
            break;
          }
        }
      }
    }
    final label = count == 1 ? '1 goal selected' : '$count goals selected';
    final bar = AtGlass(
      borderRadius: AtGlassRadii.chrome,
      strong: true,
      padding: const EdgeInsets.fromLTRB(AtSpace.space4, AtSpace.space3, AtSpace.space4, AtSpace.space3),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Semantics(
                liveRegion: true,
                child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: AtText.ui),
              ),
              TextKey('clear', onTap: desk.clearGoals, ink: true, padding: 6),
            ],
          ),
          const SizedBox(height: AtSpace.space2),
          if (count < 2)
            Padding(
              padding: const EdgeInsets.only(bottom: AtSpace.space1),
              child: Text(
                'select another goal to link',
                style: AtText.mono.copyWith(color: AtColors.mu),
              ),
            )
            else
              AtButton(
                label: allLinked ? 'Unlink goals' : 'Link goals',
                look: allLinked ? ButtonLook.ghost : ButtonLook.primary,
                small: true,
                onPressed: () => desk.linkSelected(model),
              ),
        ],
      ),
    );
    return _GlassBarEntrance(child: bar);
  }
}

class _GlassBarEntrance extends StatelessWidget {
  const _GlassBarEntrance({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: AtMotion.tEnter,
      curve: AtMotion.easeOut,
      builder: (context, in_, child) => Opacity(
        opacity: in_,
        child: Transform.translate(
          offset: Offset(0, 8 * (1 - in_)),
          child: Transform.scale(
            scale: 0.95 + 0.05 * in_,
            alignment: Alignment.bottomCenter,
            child: child,
          ),
        ),
      ),
      child: child,
    );
  }
}

/// Under the agent list of a workspace with no lead (decision CN), which has no
/// canvas to rest a finger on: what was refused or just happened, and the two
/// ways to start a note, the mic held and `Add a note`.
class ListStart extends StatelessWidget {
  const ListStart({required this.desk, required this.refusals, required this.onSettings, super.key});

  final CanvasDesk desk;
  final List<CanvasRefusal> refusals;
  final VoidCallback? onSettings;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([desk, desk.dictation]),
        builder: (context, _) {
          final line = desk.line;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (refusals.lastOrNull case final refused?)
                Padding(
                  padding: const EdgeInsets.only(bottom: AtSpace.space2),
                  child: CanvasRefused(refused: refused, onDismiss: () => desk.asks()?.dismissRefusal(refused.request)),
                ),
              if (desk.dictation.note case final note?)
                Padding(
                  padding: const EdgeInsets.only(bottom: AtSpace.space2),
                  child: VoiceNoteLine(note: note, onSettings: onSettings),
                ),
              if (line != null)
                Semantics(
                  liveRegion: true,
                  child: Text(line.text, style: AtText.label.copyWith(color: AtColors.ink)),
                ),
              // Large text takes a second row of controls rather than overflow.
              Wrap(
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: AtSpace.space2,
                children: [
                  if (line?.undo != null) TextKey('undo', onTap: desk.undo, ink: true),
                  ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: AtSizes.btnH),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _Mic(desk: desk),
                        const SizedBox(width: AtSpace.space2),
                        AtButton(
                          label: 'Add a note',
                          look: ButtonLook.ghost,
                          small: true,
                          expand: false,
                          onPressed: desk.asks() == null ? null : () => desk.addHere(still: MediaQuery.disableAnimationsOf(context)),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ],
          );
        },
      );
}

/// How far a held finger slides off the mic to drop what it was saying.
const _slideAway = 64.0;

/// Hold it and talk.
class _Mic extends StatefulWidget {
  const _Mic({required this.desk});

  final CanvasDesk desk;

  @override
  State<_Mic> createState() => _MicState();
}

class _MicState extends State<_Mic> {
  bool _down = false;
  int? _finger;
  Offset _from = Offset.zero;

  CanvasDesk get _desk => widget.desk;

  void _start({bool held = false}) {
    unawaited(HapticFeedback.selectionClick());
    unawaited(_desk.listen(still: MediaQuery.disableAnimationsOf(context), held: held));
  }

  /// A screen reader or a keyboard presses to start and again to stop.
  void _toggle() => _desk.listening == null ? _start() : unawaited(_desk.heard(kept: true));

  void _end(PointerEvent event, {required bool kept}) {
    if (event.pointer != _finger) return;
    _finger = null;
    setState(() => _down = false);
    unawaited(_desk.heard(kept: kept));
  }

  @override
  Widget build(BuildContext context) {
    final live = _desk.listening != null;
    final off = _desk.asks() == null;
    return Semantics(
      container: true,
      button: true,
      enabled: !off,
      toggled: live,
      label: 'Hold to say a thought',
      excludeSemantics: true,
      onTap: off ? null : _toggle,
      child: FocusRing(
        onActivate: off ? null : _toggle,
        child: Listener(
          onPointerDown: off
              ? null
              : (event) {
                  if (_finger != null) return;
                  _finger = event.pointer;
                  _from = event.position;
                  setState(() => _down = true);
                  _start(held: true);
                },
          onPointerMove: (event) {
            if ((event.position - _from).distance > _slideAway) _end(event, kept: false);
          },
          onPointerUp: (event) => _end(event, kept: true),
          onPointerCancel: (event) => _end(event, kept: false),
          // It keeps the touch, so a hold is never read as anything else.
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true,
            onLongPress: () {},
            onVerticalDragStart: (_) {},
            onHorizontalDragStart: (_) {},
            child: AnimatedScale(
              scale: _down ? 0.97 : 1,
              duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : AtMotion.tPress,
              curve: AtMotion.easeOut,
              child: AnimatedContainer(
                duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : AtMotion.tFade,
                curve: Curves.ease,
                width: AtSizes.hit,
                height: AtSizes.hit,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: live ? AtColors.ink : AtGlassTokens.tonalWell(),
                  borderRadius: BorderRadius.circular(AtGlassRadii.pill),
                  border: Border.all(color: live ? AtColors.ink : AtGlassTokens.border()),
                ),
                child: Glyph(GlyphShape.mic, size: 20, color: live ? AtColors.paper : AtColors.ink),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
