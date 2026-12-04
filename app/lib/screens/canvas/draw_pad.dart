/// The pad a canvas note is drawn on, over the whole screen (Open Design
/// `explorations/beyond-chat/canvas.html`, `openPad()`).
library;

import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../design/style.dart';
import '../../design/tokens.dart';
import '../../state/sketch.dart';
import '../../design/focus_ring.dart';
import 'canvas_foot.dart' show TextKey;

const _pen = 3.0;
const _railSide = 64.0;

/// Completes once the pad is closed: with the drawing's PNG on `done`, with
/// null when it was dropped.
Future<Uint8List?> showDrawPad(BuildContext context) {
  final duration = MediaQuery.disableAnimationsOf(context) ? Duration.zero : AtMotion.tExit;
  return Navigator.of(context).push<Uint8List>(
    PageRouteBuilder<Uint8List>(
      requestFocus: true,
      transitionDuration: duration,
      reverseTransitionDuration: duration,
      pageBuilder: (_, _, _) => const DrawPad(),
      transitionsBuilder: (_, animation, _, child) => RouteFade(animation: animation, child: child),
    ),
  );
}

class DrawPad extends StatefulWidget {
  const DrawPad({super.key});

  @override
  State<DrawPad> createState() => _DrawPadState();
}

class _DrawPadState extends State<DrawPad> {
  final _sketch = Sketch();
  double _width = 1;

  /// The finger that draws; others are let be.
  int? _finger;
  bool _finishing = false;

  @override
  void dispose() {
    _sketch.dispose();
    super.dispose();
  }

  bool get _front => mounted && (ModalRoute.of(context)?.isCurrent ?? false);

  void _drop() {
    if (_front) Navigator.of(context).pop();
  }

  Future<void> _done() async {
    if (_finishing || _sketch.isEmpty) return;
    _finishing = true;
    final png = await drawingPng(_sketch.strokes, pen: _pen / _width, ink: AtColors.ink, paper: AtColors.paper);
    _finishing = false;
    // Dropped while it was being encoded.
    if (png == null || !mounted || !_front) return;
    Navigator.of(context).pop(png);
  }

  void _down(PointerDownEvent event) {
    if (_finger != null) return;
    _finger = event.pointer;
    _sketch.begin(event.localPosition / _width);
  }

  void _move(PointerMoveEvent event) {
    if (event.pointer == _finger) _sketch.extend(event.localPosition / _width);
  }

  void _up(PointerEvent event) {
    if (event.pointer != _finger) return;
    _finger = null;
    _sketch.end();
  }

  /// A key that waits for a stroke.
  Widget _key(String word, VoidCallback onTap) => ListenableBuilder(
    listenable: _sketch,
    builder: (context, _) => Opacity(
      opacity: _sketch.isEmpty ? 0.5 : 1,
      child: TextKey(word, onTap: _sketch.isEmpty ? null : onTap, color: _sketch.isEmpty ? AtColors.mu : AtColors.ink),
    ),
  );

  @override
  Widget build(BuildContext context) => Semantics(
    scopesRoute: true,
    namesRoute: true,
    explicitChildNodes: true,
    label: 'Draw',
    child: Material(
      color: AtColors.bg,
      child: SafeArea(
        child: CallbackShortcuts(
          bindings: {const SingleActivator(LogicalKeyboardKey.escape): _drop},
          child: Focus(
            autofocus: true,
            child: Column(
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: AtSpace.space2),
                  decoration: BoxDecoration(
                    border: Border(bottom: BorderSide(color: AtColors.line)),
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: _railSide,
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: _Drop(onTap: _drop),
                        ),
                      ),
                      Expanded(
                        child: Text(
                          'draw',
                          textAlign: TextAlign.center,
                          style: AtText.mono.copyWith(color: AtColors.mu),
                        ),
                      ),
                      ConstrainedBox(
                        constraints: const BoxConstraints(minWidth: _railSide),
                        child: Align(
                          widthFactor: 1,
                          alignment: Alignment.centerRight,
                          child: _key('done', () => unawaited(_done())),
                        ),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.all(AtSpace.space3),
                    child: Center(
                      child: AspectRatio(
                        aspectRatio: drawingWidth / drawingHeight,
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            _width = constraints.maxWidth;
                            return Semantics(
                              container: true,
                              label: 'Drawing area. Draw with one finger.',
                              child: Listener(
                                behavior: HitTestBehavior.opaque,
                                onPointerDown: _down,
                                onPointerMove: _move,
                                onPointerUp: _up,
                                onPointerCancel: _up,
                                child: DecoratedBox(
                                  position: DecorationPosition.foreground,
                                  decoration: BoxDecoration(border: Border.all(color: AtColors.line)),
                                  child: ColoredBox(
                                    color: AtColors.paper,
                                    child: ClipRect(
                                      child: RepaintBoundary(
                                        child: CustomPaint(
                                          size: Size.infinite,
                                          painter: _SketchPainter(_sketch, AtColors.ink),
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(AtSpace.space2, 0, AtSpace.space2, AtSpace.space3),
                  child: Row(
                    children: [
                      _key('undo', _sketch.undo),
                      const SizedBox(width: AtSpace.space2),
                      _key('clear', _sketch.clear),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

class _Drop extends StatelessWidget {
  const _Drop({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    button: true,
    label: 'Drop the drawing',
    excludeSemantics: true,
    onTap: onTap,
    child: FocusRing(
      onActivate: onTap,
      child: Pressable(
        onTap: onTap,
        child: SizedBox.square(
          dimension: AtSizes.hit,
          child: Center(child: Glyph(GlyphShape.close, color: AtColors.ink)),
        ),
      ),
    ),
  );
}

class _SketchPainter extends CustomPainter {
  _SketchPainter(this.sketch, this.ink) : super(repaint: sketch);

  final Sketch sketch;
  final Color ink;

  @override
  void paint(Canvas canvas, Size size) => paintStrokes(canvas, sketch.strokes, width: size.width, pen: _pen, ink: ink);

  @override
  bool shouldRepaint(_SketchPainter old) => old.sketch != sketch || old.ink != ink;
}
