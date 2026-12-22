/// Holding a name or a row for its menu: the hold, the row that presses in
/// with it, and the claim that keeps a press from the layer around it.
library;

import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../design/tokens.dart';
import 'hold_ring.dart';

/// A target that opens its menu when held, one haptic tick on open.
///
/// Not [Pressable]: the design's hold is 450 ms, shorter than the platform's
/// long press, so the recognizer is given the duration outright. Without
/// [onTap] a tap does nothing; moving past the slop cancels, so scrolling
/// never opens it.
class HoldName extends StatefulWidget {
  const HoldName({
    required this.label,
    required this.onOpen,
    required this.child,
    this.onTap,
    this.selected,
    this.pressWithRow = false,
    this.ring = false,
    this.focusNode,
    super.key,
  });

  /// The accessible name of the button.
  final String label;
  final VoidCallback onOpen;

  /// A plain tap.
  final VoidCallback? onTap;

  /// Presses in, too, while the finger is on the rest of its [HoldRow]: the
  /// row's name stands for the row.
  final bool pressWithRow;

  /// Whether this is the pane switcher's current row; null elsewhere.
  final bool? selected;

  /// Draws Home's ring at the finger while the hold fills (decision BS), and
  /// cancels the hold at 10px of movement, so a scroll never opens it.
  final bool ring;

  /// Makes the target a keyboard stop: the context-menu key opens its menu
  /// and Enter or Space taps it. The node is where focus returns to.
  final FocusNode? focusNode;
  final Widget child;

  static const hold = AtMotion.tHold;

  /// Movement that cancels a [ring] hold.
  static const ringSlop = 10.0;

  @override
  State<HoldName> createState() => _HoldNameState();
}

class _HoldNameState extends State<HoldName> with TickerProviderStateMixin {
  bool _down = false;
  Offset? _at;

  /// The finger left its 10px: this hold opens nothing.
  bool _strayed = false;
  // The ring's clock is the hold's own, so reduced motion must not shorten it.
  late final _fill = AnimationController(vsync: this, duration: HoldName.hold, animationBehavior: AnimationBehavior.preserve);
  late final _fade = AnimationController(vsync: this, duration: AtMotion.tExit);

  @override
  void dispose() {
    _fill.dispose();
    _fade.dispose();
    super.dispose();
  }

  void _pressed(bool down) {
    if (_down != down) setState(() => _down = down);
  }

  void _ringDown(Offset at) {
    if (!widget.ring) return;
    _fade.value = 0;
    _strayed = false;
    setState(() => _at = at);
    unawaited(_fill.forward(from: 0));
  }

  void _ringCancel() {
    if (!widget.ring || _at == null || _fade.isAnimating) return;
    unawaited(_fill.animateBack(0, duration: AtMotion.tPress, curve: AtMotion.easeOut));
  }

  void _moved(PointerMoveEvent event) {
    final from = _at;
    if (!widget.ring || from == null || _strayed) return;
    final here = (context.findRenderObject() as RenderBox?)?.globalToLocal(event.position);
    if (here != null && (here - from).distance > HoldName.ringSlop) {
      _strayed = true;
      _ringCancel();
    }
  }

  void _fired() {
    _pressed(false);
    if (!_strayed) _open();
  }

  void _open() {
    HapticFeedback.lightImpact();
    if (widget.ring && _at != null) unawaited(_fade.forward(from: 0));
    widget.onOpen();
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.contextMenu) {
      _open();
      return KeyEventResult.handled;
    }
    final tap = widget.onTap;
    if (tap != null && (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.space)) {
      tap();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final row = widget.pressWithRow && _RowPress.of(context);
    final at = _at;
    final target = Listener(
      onPointerMove: _moved,
      child: HoldClaim(
        child: Semantics(
        button: true,
        selected: widget.selected,
        label: widget.label,
        onTap: widget.onTap ?? widget.onOpen,
        onLongPress: widget.onOpen,
        excludeSemantics: true,
        child: RawGestureDetector(
          behavior: HitTestBehavior.opaque,
          gestures: <Type, GestureRecognizerFactory>{
            if (widget.onTap != null)
              TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
                TapGestureRecognizer.new,
                (recognizer) => recognizer.onTap = widget.onTap,
              ),
            LongPressGestureRecognizer:
                GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
              () => LongPressGestureRecognizer(duration: HoldName.hold),
              (recognizer) {
                recognizer.onLongPressDown = (details) {
                  _pressed(true);
                  _ringDown(details.localPosition);
                };
                recognizer.onLongPressCancel = () {
                  _pressed(false);
                  _ringCancel();
                };
                recognizer.onLongPressEnd = (_) => _pressed(false);
                recognizer.onLongPress = _fired;
              },
            ),
          },
          child: AnimatedScale(
            scale: _down || row ? 0.97 : 1,
            duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : AtMotion.tPress,
            curve: AtMotion.easeOut,
            child: at == null
                ? widget.child
                : Stack(
                    fit: StackFit.passthrough,
                    clipBehavior: Clip.none,
                    children: [
                      widget.child,
                      Positioned(
                        left: at.dx - holdRingSize / 2,
                        top: at.dy - holdRingSize / 2,
                        child: IgnorePointer(
                          child: ExcludeSemantics(
                            child: AnimatedBuilder(
                              animation: Listenable.merge([_fill, _fade]),
                              builder: (context, _) => HoldRingView(hold: _fill, fade: _fade),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
          ),
        ),
        ),
      ),
      );
    final node = widget.focusNode;
    return node == null ? target : Focus(focusNode: node, onKeyEvent: _key, child: target);
  }
}

/// The rest of a workspace row taps and holds like its name, so the finger
/// need not find the name. A control in the row claims its own presses;
/// anywhere else, the name presses in.
class HoldRow extends StatefulWidget {
  const HoldRow({required this.onOpen, required this.child, this.onTap, super.key});

  final VoidCallback onOpen;
  final VoidCallback? onTap;
  final Widget child;

  @override
  State<HoldRow> createState() => _HoldRowState();
}

class _HoldRowState extends State<HoldRow> {
  final _down = ValueNotifier<bool>(false);

  /// The finger came down on something in the row that holds for itself.
  bool _claimed = false;

  @override
  void dispose() {
    _down.dispose();
    super.dispose();
  }

  void _pressed(bool down) => _down.value = down;

  @override
  Widget build(BuildContext context) => HoldClaim(
        // Listeners run deepest first, so a claim inside the row is made before this reads it.
        child: Listener(
          onPointerDown: (event) => _claimed = HoldClaim.claimed(event.pointer),
          child: RawGestureDetector(
            behavior: HitTestBehavior.opaque,
            gestures: <Type, GestureRecognizerFactory>{
              if (widget.onTap != null)
                TapGestureRecognizer: GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
                  TapGestureRecognizer.new,
                  (recognizer) => recognizer.onTap = () {
                    if (!_claimed) widget.onTap?.call();
                  },
                ),
              LongPressGestureRecognizer:
                  GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
                () => LongPressGestureRecognizer(duration: HoldName.hold),
                (recognizer) {
                  recognizer.onLongPressDown = (_) => _pressed(!_claimed);
                  recognizer.onLongPressCancel = () => _pressed(false);
                  recognizer.onLongPressEnd = (_) => _pressed(false);
                  recognizer.onLongPress = () {
                    _pressed(false);
                    if (_claimed) return;
                    HapticFeedback.lightImpact();
                    widget.onOpen();
                  };
                },
              ),
            },
            child: _RowPress(notifier: _down, child: widget.child),
          ),
        ),
      );
}

class _RowPress extends InheritedNotifier<ValueNotifier<bool>> {
  const _RowPress({required super.notifier, required super.child});

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_RowPress>()?.notifier?.value ?? false;
}

/// Marks a press as taken by something that holds for its own menu (a name,
/// an agent icon) or scrolls sideways (the tile strip), so [HoldSpace] around
/// it neither shows its ring nor opens the Home menu.
class HoldClaim extends StatelessWidget {
  const HoldClaim({required this.child, this.keepsHold = false, super.key});

  final Widget child;

  /// For a child whose own hold is slower than ours, as selecting text is:
  /// [HoldSpace] must not even compete, or it takes the hold first.
  final bool keepsHold;

  static int? _pointer;
  static int? _kept;

  static bool claimed(int pointer) => _pointer == pointer;

  static bool kept(int pointer) => _kept == pointer;

  @override
  Widget build(BuildContext context) => Listener(
        onPointerDown: (event) {
          _pointer = event.pointer;
          if (keepsHold) _kept = event.pointer;
        },
        child: child,
      );
}
