/// What sits under the canvas: what the host refused, what was brought in from
/// outside, and either the hint with its undo and the mic, or what you
/// gathered and what it can become (Open Design
/// `explorations/beyond-chat/canvas.html`).
library;

import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../design/style.dart';
import '../../design/tokens.dart';
import '../../state/canvas_aside.dart';
import '../../state/canvas_acts.dart';
import '../composer.dart';
import '../focus_ring.dart';
import '../menu_parts.dart';
import 'canvas_controller.dart' show springProgress;
import 'canvas_desk.dart';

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

class CanvasFoot extends StatelessWidget {
  const CanvasFoot({
    required this.desk,
    required this.refusals,
    required this.onAddToGoal,
    required this.onSort,
    required this.onSettings,
    this.surface = true,
    super.key,
  });

  final CanvasDesk desk;
  final List<CanvasRefusal> refusals;
  final VoidCallback onAddToGoal;
  final VoidCallback onSort;
  final VoidCallback? onSettings;

  /// Whether it sits under a canvas: under an agent list there is nothing to
  /// double-tap or drag, so the hint says nothing until something happens.
  final bool surface;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([desk, desk.dictation]),
        builder: (context, _) {
          final gathered = desk.gathered.length;
          final refused = refusals.lastOrNull;
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (refused != null) _Refused(refused: refused, onDismiss: () => desk.asks()?.dismissRefusal(refused.request)),
              if (desk.dictation.note case final note?)
                Padding(
                  padding: const EdgeInsets.only(bottom: AtSpace.space2),
                  child: VoiceNoteLine(note: note, onSettings: onSettings),
                ),
              if (gathered > 0)
                _Gather(desk: desk, count: gathered, onAddToGoal: onAddToGoal)
              else ...[
                BroughtTray(desk: desk),
                const SizedBox(height: AtSpace.space1),
                _Bar(desk: desk, onSort: onSort, hint: surface),
              ],
            ],
          );
        },
      );
}

/// BR's refusal: what did not happen over the host's reason. A tap puts it
/// away.
class _Refused extends StatelessWidget {
  const _Refused({required this.refused, required this.onDismiss});

  final CanvasRefusal refused;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) => Semantics(
        container: true,
        onDismiss: onDismiss,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onDismiss,
          child: Padding(
            padding: const EdgeInsets.only(bottom: AtSpace.space2),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                MenuNote(refused.line, alert: true),
                const SizedBox(height: AtSpace.space2),
                CodeTile(refused.reason, maxHeight: 96),
              ],
            ),
          ),
        ),
      );
}

/// The hint, or what just happened, on its own row over the controls: beside
/// them a phone left it a few letters a line.
class _Bar extends StatelessWidget {
  const _Bar({required this.desk, required this.onSort, required this.hint});

  final CanvasDesk desk;
  final VoidCallback onSort;
  final bool hint;

  @override
  Widget build(BuildContext context) {
    final line = desk.line;
    final sortable = desk.sortable.length;
    final undo = line?.undo != null;
    final sort = desk.sortOffered && sortable >= 3;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (line?.text ?? (hint ? canvasHint : null) case final said?)
          Semantics(
            liveRegion: true,
            child: Text(said, style: AtText.label.copyWith(color: AtColors.ink)),
          ),
        // Large text takes a second row of controls rather than overflow.
        Wrap(
          alignment: WrapAlignment.end,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: AtSpace.space2,
          children: [
            if (undo || sort)
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (undo) TextKey('undo', onTap: desk.undo, ink: true),
                  if (sort)
                    TextKey(
                      'sort these $sortable',
                      label: 'Have an agent sort the $sortable loose notes into bundles. Nothing moves until you tap.',
                      onTap: onSort,
                      ink: true,
                      padding: AtSpace.space2,
                    ),
                ],
              ),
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
                    onPressed: desk.asks() == null
                        ? null
                        : () => desk.startNote(desk.inView(0.5, 0.4, const Offset(-84, -24)), still: MediaQuery.disableAnimationsOf(context)),
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }
}

/// How far a held finger slides off the mic to drop what it was saying.
const _slideAway = 64.0;

/// Hold it and talk. It is the only thing on the canvas that listens.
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
              duration: AtMotion.tPress,
              curve: AtMotion.easeOut,
              child: AnimatedContainer(
                duration: AtMotion.tFade,
                curve: Curves.ease,
                width: AtSizes.hit,
                height: AtSizes.hit,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: live ? AtColors.ink : AtColors.bg,
                  border: Border.all(color: live ? AtColors.ink : AtColors.line),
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

class _Gather extends StatelessWidget {
  const _Gather({required this.desk, required this.count, required this.onAddToGoal});

  final CanvasDesk desk;
  final int count;
  final VoidCallback onAddToGoal;

  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    final bar = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Semantics(
                liveRegion: true,
                child: Text('$count gathered', maxLines: 1, overflow: TextOverflow.ellipsis, style: AtText.ui),
              ),
            ),
            // At 360 wide the count keeps what these leave.
            TextKey('add to goal…', onTap: desk.aside.homes.isEmpty ? null : onAddToGoal, ink: true, padding: 6),
            const SizedBox(width: AtSpace.space1),
            TextKey('discard', onTap: desk.discard, ink: true, padding: 6),
            const SizedBox(width: AtSpace.space1),
            TextKey('clear', onTap: desk.clear, ink: true, padding: 6),
          ],
        ),
        const SizedBox(height: AtSpace.space2),
        Row(
          children: [
            Expanded(
              child: AtButton(
                label: 'Think it through',
                look: ButtonLook.ghost,
                small: true,
                onPressed: desk.picked.any((card) => card.note != null) ? desk.think : null,
              ),
            ),
            const SizedBox(width: AtSpace.space2),
            Expanded(child: AtButton(label: 'Make a goal', small: true, onPressed: desk.makeGoal)),
          ],
        ),
      ],
    );
    return still
        ? bar
        : TweenAnimationBuilder<double>(
            tween: Tween(begin: 0, end: 1),
            duration: AtMotion.tFade,
            curve: AtMotion.easeOut,
            builder: (context, in_, child) => Opacity(opacity: in_, child: child),
            child: bar,
          );
  }
}

/// What was shared into the app and waits: a tap puts it on the canvas, a pull
/// upwards drags it there, and its suggestion files it in one tap.
class BroughtTray extends StatelessWidget {
  const BroughtTray({required this.desk, super.key});

  final CanvasDesk desk;

  @override
  Widget build(BuildContext context) {
    final items = desk.aside.tray;
    final head = items.isEmpty ? '// share to Redil from any app and it waits here' : '// brought in · ${items.length}';
    return SizedBox(
      height: _height(context),
      child: items.isEmpty
          ? Align(alignment: Alignment.centerLeft, child: Lbl(head))
          : ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: items.length + 1,
              separatorBuilder: (_, _) => const SizedBox(width: AtSpace.space2),
              itemBuilder: (context, i) => i == 0
                  ? Center(child: Lbl(head))
                  : _Chip(key: ValueKey(items[i - 1].id), item: items[i - 1], desk: desk),
            ),
    );
  }

  static double _height(BuildContext context) =>
      AtSizes.btnH * (MediaQuery.textScalerOf(context).scale(10) / 10).clamp(1.0, 2.0);
}

class _Chip extends StatefulWidget {
  const _Chip({required this.item, required this.desk, super.key});

  final TrayItem item;
  final CanvasDesk desk;

  @override
  State<_Chip> createState() => _ChipState();
}

class _ChipState extends State<_Chip> with SingleTickerProviderStateMixin {
  /// The way home of a ghost let go outside the canvas: 0 where it was dropped,
  /// 1 back on its chip.
  late final AnimationController _back = AnimationController.unbounded(vsync: this)
    ..addListener(() => _at.value = Offset.lerp(_dropped, _from, _back.value)!);
  final _at = ValueNotifier<Offset>(Offset.zero);
  OverlayEntry? _ghost;
  Offset _from = Offset.zero;
  Offset _dropped = Offset.zero;
  Offset _finger = Offset.zero;

  TrayItem get _item => widget.item;

  @override
  void dispose() {
    _ghost?.remove();
    _ghost?.dispose();
    _back.dispose();
    _at.dispose();
    super.dispose();
  }

  void _place() {
    if (_item.waiting) return;
    final desk = widget.desk;
    desk.placeBrought(_item.id, desk.inView(0.5, 0.4, const Offset(-84, -24)));
  }

  void _file() => widget.desk.fileBrought(_item);

  void _lift(DragStartDetails details) {
    if (widget.desk.asks() == null || _item.waiting) return;
    if (_ghost != null) {
      // Caught on its way home.
      _back.stop();
      _finger = details.globalPosition;
      unawaited(HapticFeedback.selectionClick());
      return;
    }
    final box = context.findRenderObject()! as RenderBox;
    final overlay = Overlay.of(context);
    final under = overlay.context.findRenderObject()! as RenderBox;
    _from = box.localToGlobal(Offset.zero, ancestor: under);
    _finger = details.globalPosition;
    _at.value = _from;
    _ghost = OverlayEntry(
      builder: (_) => ValueListenableBuilder(
        valueListenable: _at,
        builder: (context, at, child) => Positioned(left: at.dx, top: at.dy, width: 168, child: child!),
        child: IgnorePointer(child: _DragGhost(item: _item)),
      ),
    );
    overlay.insert(_ghost!);
    unawaited(HapticFeedback.selectionClick());
    setState(() {});
  }

  void _follow(DragUpdateDetails details) {
    if (_ghost == null) return;
    // The lift is upwards only; the ghost then goes wherever the finger does.
    _at.value += details.globalPosition - _finger;
    _finger = details.globalPosition;
  }

  void _letGo({required bool kept, Offset velocity = Offset.zero}) {
    if (_ghost == null) return;
    final world = kept ? widget.desk.dropAt?.call(_finger) : null;
    if (world != null) {
      _clear();
      widget.desk.placeBrought(_item.id, world - const Offset(84, 24));
      return;
    }
    if (MediaQuery.disableAnimationsOf(context)) {
      _clear();
      return;
    }
    _dropped = _at.value;
    final way = _from - _dropped;
    final far = way.distanceSquared;
    final thrown = far < 1 ? 0.0 : (velocity.dx * way.dx + velocity.dy * way.dy) / far;
    _back.value = 0;
    unawaited(_back.animateWith(springProgress(thrown)).then((_) {
      if (mounted) _clear();
    }));
  }

  void _clear() {
    _ghost?.remove();
    _ghost?.dispose();
    _ghost = null;
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final home = _item.home;
    return AnimatedOpacity(
      opacity: _ghost != null
          ? 0.3
          : _item.waiting
              ? 0.6
              : 1,
      duration: AtMotion.tFade,
      curve: AtMotion.easeOut,
      child: DecoratedBox(
        decoration: BoxDecoration(color: AtColors.tile, border: Border.all(color: AtColors.line)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
              container: true,
              button: true,
              label: '${_item.kind}, ${_item.age}: ${_item.text}. Put it on the canvas.',
              excludeSemantics: true,
              onTap: _place,
              child: FocusRing(
                onActivate: _place,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  excludeFromSemantics: true,
                  dragStartBehavior: DragStartBehavior.down,
                  onVerticalDragStart: _lift,
                  onVerticalDragUpdate: _follow,
                  onVerticalDragEnd: (end) => _letGo(kept: true, velocity: end.velocity.pixelsPerSecond),
                  onVerticalDragCancel: () => _letGo(kept: false),
                  child: Pressable(
                    onTap: _place,
                    child: Container(
                      width: 176,
                      padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Lbl(_item.label),
                          const SizedBox(height: AtSpace.spaceHalf),
                          Text(_item.text.replaceAll('\n', ' '), maxLines: 1, overflow: TextOverflow.ellipsis, style: AtText.mono),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (home != null)
              Semantics(
                container: true,
                button: true,
                label: home.stalled
                    ? '${home.title}, goal ${home.id}, is stalled. Open it first.'
                    : 'File it in ${home.title}, goal ${home.id}',
                excludeSemantics: true,
                onTap: _file,
                child: FocusRing(
                  onActivate: _file,
                  child: Pressable(
                    onTap: _file,
                    child: Container(
                      constraints: const BoxConstraints(minWidth: AtSizes.hit),
                      padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3),
                      decoration: BoxDecoration(border: Border(left: BorderSide(color: AtColors.line))),
                      child: Center(
                        widthFactor: 1,
                        child: Text.rich(
                          TextSpan(children: [
                            TextSpan(text: '→ ${home.name} '),
                            TextSpan(text: '#${home.id}', style: TextStyle(color: AtColors.mu)),
                            if (home.stalled) const TextSpan(text: ' · stalled'),
                          ]),
                          maxLines: 1,
                          style: AtText.mono.copyWith(color: AtColors.ink),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// The copy of a brought-in thing that follows your finger.
class _DragGhost extends StatelessWidget {
  const _DragGhost({required this.item});

  final TrayItem item;

  // It rides the overlay, outside any screen's text style.
  @override
  Widget build(BuildContext context) => DefaultTextStyle(
        style: AtText.ui,
        child: Transform.scale(
          scale: MediaQuery.disableAnimationsOf(context) ? 1 : 1.03,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: AtSpace.space3, vertical: 10),
            decoration: BoxDecoration(color: AtColors.tile, border: Border.all(color: AtColors.line)),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Lbl('brought in · ${item.kind}'),
                const SizedBox(height: AtSpace.space1),
                Text(item.text, maxLines: 3, overflow: TextOverflow.ellipsis, style: AtText.small.copyWith(height: 1.4)),
              ],
            ),
          ),
        ),
      );
}
