import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../design/focus_ring.dart';
import '../design/style.dart';
import '../design/theme.dart';
import '../design/tokens.dart';
import '../screen_awake.dart';
import '../state/media.dart';

/// Completes once the viewer is closed.
Future<void> showPhotoViewer(
  BuildContext context,
  List<MediaPreview?> photos,
  int initial,
) {
  final duration = MediaQuery.disableAnimationsOf(context)
      ? Duration.zero
      : AtMotion.tExit;
  return Navigator.of(context).push<void>(
    PageRouteBuilder<void>(
      settings: const RouteSettings(name: terminalRoute),
      requestFocus: true,
      transitionDuration: duration,
      reverseTransitionDuration: duration,
      pageBuilder: (_, _, _) => _PhotoViewer(photos: photos, initial: initial),
      transitionsBuilder: (_, animation, _, child) => RouteFade(animation: animation, child: child),
    ),
  );
}

class _PhotoViewer extends StatefulWidget {
  const _PhotoViewer({required this.photos, required this.initial});

  final List<MediaPreview?> photos;
  final int initial;

  @override
  State<_PhotoViewer> createState() => _PhotoViewerState();
}

class _PhotoViewerState extends State<_PhotoViewer> {
  static const _thumbExtent = AtSizes.btnH + AtSpace.space1;
  static const _stripPadding = AtSpace.edgeInput;

  late final _pages = PageController(initialPage: widget.initial);
  final _strip = ScrollController();
  late int _index = widget.initial;

  @override
  void initState() {
    super.initState();
    _showCurrentThumb();
  }

  @override
  void dispose() {
    _strip.dispose();
    _pages.dispose();
    super.dispose();
  }

  void _showCurrentThumb() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_strip.hasClients) return;
      final current = _strip.position;
      final start = _stripPadding + _index * _thumbExtent;
      final end = start + _thumbExtent;
      final minOffset = math.max(0.0, end - current.viewportDimension);
      final maxOffset = math.min(start, current.maxScrollExtent);
      final offset = current.pixels.clamp(
        math.min(minOffset, maxOffset),
        maxOffset,
      );
      if (offset != current.pixels) _strip.jumpTo(offset.toDouble());
    });
  }

  void _show(int index, {bool animate = true}) {
    if (!_pages.hasClients || index < 0 || index >= widget.photos.length) return;
    if (animate &&
        !MediaQuery.disableAnimationsOf(context) &&
        (index - _index).abs() == 1) {
      unawaited(
        _pages.animateToPage(
          index,
          duration: AtMotion.tFade,
          curve: AtMotion.easeOut,
        ),
      );
    } else {
      _pages.jumpToPage(index);
    }
  }

  void _close() => Navigator.of(context).pop();

  @override
  Widget build(BuildContext context) {
    final many = widget.photos.length > 1;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: systemBarsOn(AtColors.ink),
      child: Material(
        color: AtColors.ink,
        child: SafeArea(
          child: CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.escape): _close,
              const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
                  _show(_index - 1, animate: false),
              const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
                  _show(_index + 1, animate: false),
            },
            child: Column(
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AtSpace.edgeInput,
                  ),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 52),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        Expanded(
                          child: Lbl('attachments', color: AtColors.paper),
                        ),
                        Semantics(
                          container: true,
                          liveRegion: true,
                          label: 'Photo ${_index + 1} of ${widget.photos.length}',
                          excludeSemantics: true,
                          child: Lbl(
                            '${_index + 1} / ${widget.photos.length}',
                            color: AtColors.paper,
                          ),
                        ),
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: _ViewerButton(
                              autofocus: true,
                              label: 'Close image viewer',
                              onPressed: _close,
                              child: Glyph(
                                GlyphShape.close,
                                color: AtColors.paper,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                Rule(color: AtColors.inkSoft),
                Expanded(
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      PageView.builder(
                        controller: _pages,
                        itemCount: widget.photos.length,
                        onPageChanged: (index) {
                          setState(() => _index = index);
                          _showCurrentThumb();
                        },
                        itemBuilder: (context, index) => Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AtSpace.edgeSheet,
                            vertical: AtSpace.space4,
                          ),
                          child: _ViewerImage(
                            preview: widget.photos[index],
                            fit: BoxFit.contain,
                          ),
                        ),
                      ),
                      if (_index > 0)
                        Align(
                          alignment: Alignment.centerLeft,
                          child: _ViewerButton(
                            label: 'Previous image',
                            onPressed: () => _show(_index - 1),
                            child: RotatedBox(
                              quarterTurns: 1,
                              child: Glyph(
                                GlyphShape.chevronDown,
                                color: AtColors.paper,
                              ),
                            ),
                          ),
                        ),
                      if (_index < widget.photos.length - 1)
                        Align(
                          alignment: Alignment.centerRight,
                          child: _ViewerButton(
                            label: 'Next image',
                            onPressed: () => _show(_index + 1),
                            child: RotatedBox(
                              quarterTurns: 3,
                              child: Glyph(
                                GlyphShape.chevronDown,
                                color: AtColors.paper,
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
                if (many) ...[
                  Rule(color: AtColors.inkSoft),
                  Center(
                    child: SizedBox(
                      width:
                          2 * _stripPadding + widget.photos.length * _thumbExtent,
                      height: AtSizes.btnH + 24,
                      child: ListView.builder(
                        controller: _strip,
                        primary: false,
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.fromLTRB(
                          _stripPadding,
                          10,
                          _stripPadding,
                          14,
                        ),
                        itemExtent: _thumbExtent,
                        itemCount: widget.photos.length,
                        itemBuilder: (context, index) => Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: AtSpace.spaceHalf,
                          ),
                          child: _ViewerButton(
                            label: 'Show photo ${index + 1}',
                            selected: index == _index,
                            onPressed: () => _show(index),
                            child: Padding(
                              padding: const EdgeInsets.all(3),
                              child: _ViewerImage(
                                preview: widget.photos[index],
                                fit: BoxFit.cover,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _ViewerButton extends StatelessWidget {
  const _ViewerButton({
    required this.label,
    required this.onPressed,
    required this.child,
    this.autofocus = false,
    this.selected,
  });

  final String label;
  final VoidCallback onPressed;
  final Widget child;
  final bool autofocus;
  final bool? selected;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    label: label,
    selected: selected,
    child: FocusRing(
      autofocus: autofocus,
      color: AtColors.paper,
      inside: true,
      onActivate: onPressed,
      child: Pressable(
        onTap: onPressed,
        child: Container(
          width: selected == null ? AtSizes.hit : AtSizes.btnH,
          height: selected == null ? AtSizes.hit : AtSizes.btnH,
          // A thumbnail keeps its edge whether or not it is drawn, so picking
          // it moves nothing.
          decoration: BoxDecoration(
            color: AtColors.ink,
            border: selected == null
                ? null
                : Border.all(color: selected == true ? AtColors.paper : AtColors.ink),
          ),
          child: Center(child: child),
        ),
      ),
    ),
  );
}

class _ViewerImage extends StatelessWidget {
  const _ViewerImage({required this.preview, required this.fit});

  final MediaPreview? preview;
  final BoxFit fit;

  @override
  Widget build(BuildContext context) {
    final bytes = preview?.bytes;
    final placeholder = Center(child: Lbl('photo', color: AtColors.muInv));
    if (bytes == null || bytes.isEmpty) return placeholder;
    return Image.memory(
      bytes,
      width: double.infinity,
      height: double.infinity,
      fit: fit,
      excludeFromSemantics: true,
      errorBuilder: (_, _, _) => placeholder,
    );
  }
}
