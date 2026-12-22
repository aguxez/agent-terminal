/// What floats over the canvas, which runs to the screen's bottom edge (Open
/// Design `explorations/beyond-chat/canvas.html`): the connection at the top;
/// the finished goals and what was brought in at the two bottom corners, with
/// what was refused or just happened over them while it lasts; and the two keys
/// that say what the gestures do, seen only by a keyboard on them.
library;

import 'dart:async';

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';

import '../../design/focus_ring.dart';
import '../../design/glass.dart';
import '../../design/style.dart';
import '../../design/tokens.dart';
import '../../state/canvas_acts.dart';
import '../composer.dart';
import '../menu_parts.dart';
import 'canvas_desk.dart';
import 'canvas_foot.dart' show TextKey;

class CanvasOver extends StatelessWidget {
  const CanvasOver({
    required this.desk,
    required this.refusals,
    required this.onBrought,
    required this.onSort,
    required this.onSettings,
    required this.bottom,
    this.top = const [],
    this.said = const [],
    this.shelf,
    this.onStartLead,
    super.key,
  });

  final CanvasDesk desk;
  final List<CanvasRefusal> refusals;
  final VoidCallback onBrought;
  final VoidCallback onSort;
  final VoidCallback? onSettings;

  /// How far the corners stand off the bottom edge.
  final double bottom;

  /// The lines over the head of the canvas: the connection, the board.
  final List<Widget> top;

  /// Other lines that last a while, over the canvas line.
  final List<Widget> said;

  /// The way to the finished goals, in the left corner.
  final Widget? shelf;

  /// Keyboard-accessible equivalent of the 2-finger 1 s hold to open a 1-on-1
  /// session with the workspace's configured lead.
  final VoidCallback? onStartLead;

  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    final asks = desk.asks() != null;
    final waiting = desk.aside.tray.length;
    final sortable = desk.sortable.length;
    // A note being typed has the canvas: no passing line lies over it.
    final typing = desk.typing != null;
    final line = typing ? null : desk.line;
    final sort = !typing && desk.sortOffered && sortable >= 3 && desk.gathered.isEmpty;
    final lines = <Widget>[
      if (refusals.lastOrNull case final refused? when !typing)
        CanvasCard(
          key: ValueKey('refused ${refused.request}'),
          padding: const EdgeInsets.all(AtSpace.space3),
          child: CanvasRefused(refused: refused, onDismiss: () => desk.asks()?.dismissRefusal(refused.request)),
        ),
      if (desk.dictation.note case final note?)
        CanvasCard(
          key: const ValueKey('voice note'),
          padding: const EdgeInsets.all(AtSpace.space3),
          child: FocusRing(inside: true, onActivate: desk.dictation.clearNote, child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: desk.dictation.clearNote,
            child: VoiceNoteLine(note: note, onSettings: onSettings),
          )),
        ),
      ...said,
      if (line != null || sort)
        CanvasCard(
          key: const ValueKey('canvas line'),
          padding: const EdgeInsets.only(left: AtSpace.space3),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: AtSizes.hit),
            // Large text takes a second row rather than overflow.
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: AtSpace.space2,
              children: [
                Semantics(
                  liveRegion: true,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: AtSpace.space2),
                    child: Text(line?.text ?? '', style: AtText.label.copyWith(color: AtColors.ink)),
                  ),
                ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (line?.undo != null) TextKey('undo', onTap: desk.undo, ink: true),
                    if (sort)
                      TextKey(
                        'sort these $sortable',
                        label: 'Have an agent sort the $sortable loose notes into bundles. Nothing moves until you tap.',
                        onTap: onSort,
                        ink: true,
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
    ];
    return Stack(
      fit: StackFit.expand,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(AtSpace.space3, AtSpace.space3, AtSpace.space3, bottom),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final line in top)
                Padding(padding: const EdgeInsets.only(bottom: AtSpace.space2), child: line),
              Expanded(
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: SingleChildScrollView(
                    reverse: true,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final line in lines)
                          Padding(key: line.key, padding: const EdgeInsets.only(bottom: AtSpace.space2), child: line),
                      ],
                    ),
                  ),
                ),
              ),
              // With large text the right corner takes its own row.
              Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.end,
                runSpacing: AtSpace.space2,
                children: [
                  shelf ?? const SizedBox.shrink(),
                  if (waiting > 0) BroughtButton(count: waiting, onTap: onBrought),
                ],
              ),
            ],
          ),
        ),
        if (onStartLead != null)
          Positioned(
            left: AtSpace.space3,
            top: AtSpace.space3 + AtSizes.hit,
            child: _Unseen(
              child: TextKey(
                'New agent',
                ink: true,
                label: 'Start a 1-on-1 session with the configured lead',
                onTap: onStartLead,
              ),
            ),
          ),
        if (asks) ...[
          Positioned(
            left: AtSpace.space3,
            top: AtSpace.space3,
            child: _Unseen(child: TextKey('Add a note', ink: true, onTap: () => desk.addHere(still: still))),
          ),
          if (desk.hears)
            Positioned(
              right: AtSpace.space3,
              top: AtSpace.space3,
              child: _Unseen(
                child: TextKey(
                  'Say a note',
                  ink: true,
                  label: desk.listening == null ? 'Say a note' : 'Say a note, listening. Press to stop.',
                  onTap: () => unawaited(desk.listening == null ? desk.listen(still: still) : desk.heard(kept: true)),
                ),
              ),
            ),
        ],
      ],
    );
  }
}

/// A line or a button standing over the canvas.
class CanvasCard extends StatelessWidget {
  const CanvasCard({required this.child, this.padding = EdgeInsets.zero, super.key});

  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final card = AtGlass(
      borderRadius: AtGlassRadii.chrome,
      strong: true,
      padding: padding,
      child: child,
    );
    return MediaQuery.disableAnimationsOf(context)
        ? card
        : TweenAnimationBuilder<double>(
            tween: Tween(begin: 0, end: 1),
            duration: AtMotion.tFade,
            curve: AtMotion.easeOut,
            builder: (context, in_, child) => Opacity(
              opacity: in_,
              child: Transform.translate(
                offset: Offset(0, 6 * (1 - in_)),
                child: Transform.scale(
                  scale: 0.97 + 0.03 * in_,
                  alignment: Alignment.bottomCenter,
                  child: child,
                ),
              ),
            ),
            child: card,
          );
  }
}

/// The way to what was shared into the app and waits, over the right corner.
class BroughtButton extends StatelessWidget {
  const BroughtButton({required this.count, required this.onTap, super.key});

  final int count;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        container: true,
        button: true,
        label: '$count brought in from other apps. Open them.',
        excludeSemantics: true,
        onTap: onTap,
        child: FocusRing(
          onActivate: onTap,
          child: Pressable(
            onTap: onTap,
            child: AtGlass(
              borderRadius: AtGlassRadii.pill,
              strong: true,
              padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3),
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: AtSizes.hit),
                child: Center(
                  widthFactor: 1,
                  heightFactor: 1,
                  child: Text('brought in · $count', style: AtText.mono.copyWith(color: AtColors.ink)),
                ),
              ),
            ),
          ),
        ),
      );
}

/// BR's refusal: what did not happen over the host's reason. A tap puts it
/// away.
class CanvasRefused extends StatelessWidget {
  const CanvasRefused({required this.refused, required this.onDismiss, super.key});

  final CanvasRefusal refused;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) => Semantics(
        container: true,
        onDismiss: onDismiss,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onDismiss,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              MenuNote(refused.line, alert: true),
              const SizedBox(height: AtSpace.space2),
              CodeTile(refused.reason, maxHeight: 96, selectable: false),
            ],
          ),
        ),
      );
}

/// A key that is there for a keyboard or a screen reader, so a gesture is never
/// the only way in: it is seen only while focused, and takes no touch before.
class _Unseen extends StatefulWidget {
  const _Unseen({required this.child});

  final Widget child;

  @override
  State<_Unseen> createState() => _UnseenState();
}

class _UnseenState extends State<_Unseen> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) => Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onFocusChange: (focused) => setState(() => _focused = focused),
        child: Opacity(
          opacity: _focused ? 1 : 0,
          alwaysIncludeSemantics: true,
          child: _Untouched(
            untouched: !_focused,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: AtGlassTokens.tonalSurface(),
                borderRadius: BorderRadius.circular(AtGlassRadii.pill),
                border: Border.all(color: AtGlassTokens.border()),
              ),
              child: widget.child,
            ),
          ),
        ),
      );
}

/// Lets a touch through to the canvas. `IgnorePointer` would take the screen
/// reader's press with it.
class _Untouched extends SingleChildRenderObjectWidget {
  const _Untouched({required this.untouched, required super.child});

  final bool untouched;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderUntouched(untouched);

  @override
  void updateRenderObject(BuildContext context, _RenderUntouched renderObject) => renderObject.untouched = untouched;
}

class _RenderUntouched extends RenderProxyBox {
  _RenderUntouched(this.untouched);

  bool untouched;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) =>
      !untouched && super.hitTest(result, position: position);
}
