/// Photos and videos as tiles: in a sent message, on a canvas note and in the
/// media sheet.
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/media.dart';
import 'focus_ring.dart';
import 'photo_viewer.dart';

/// A square crop, or the full frame for a lone photo. Media this phone has no
/// preview of (sent from elsewhere, or before a restart) is a plain ink tile.
class MediaTile extends StatelessWidget {
  const MediaTile({
    required this.kind,
    this.bytes,
    this.seconds,
    this.fit = BoxFit.cover,
    this.small = false,
    super.key,
  });

  final MediaKind kind;
  final Uint8List? bytes;
  final int? seconds;
  final BoxFit fit;

  /// A tile that may be narrower than its duration badge, which then shrinks.
  final bool small;

  @override
  Widget build(BuildContext context) {
    final image = bytes;
    return ColoredBox(
      color: AtColors.ink2,
      child: Stack(
        fit: StackFit.passthrough,
        children: [
          if (image != null && image.isNotEmpty)
            Image.memory(
              image,
              fit: fit,
              gaplessPlayback: true,
              width: double.infinity,
              height: double.infinity,
              errorBuilder: (_, _, _) =>
                  _Word(kind),
            )
          else
            _Word(kind),
          if (kind == MediaKind.video && seconds != null)
            if (small)
              Positioned(
                left: 2,
                right: 2,
                bottom: 2,
                child: Align(
                  alignment: Alignment.bottomLeft,
                  child: FittedBox(fit: BoxFit.scaleDown, child: DurationBadge(seconds: seconds!)),
                ),
              )
            else
              Positioned(left: 6, bottom: 6, child: DurationBadge(seconds: seconds!)),
        ],
      ),
    );
  }
}

/// How long what `remove` takes off a typed note takes to leave it.
const noteRemoveTime = Duration(milliseconds: 160);

/// What a typed note's tiles can have done to them: [marked] is the one
/// picked, [going] the one on its way off, and a tap [pick]s.
typedef NotePicks = ({Media? marked, Media? going, ValueChanged<Media> pick});

/// Something a typed note carries that a tap picks: a toggle that fades and
/// shrinks a little once it is [going]. With reduced motion it only fades.
class PickToggle extends StatefulWidget {
  const PickToggle({
    required this.label,
    required this.selected,
    required this.going,
    required this.onPick,
    required this.child,
    super.key,
  });

  final String label;
  final bool selected;
  final bool going;
  final VoidCallback onPick;
  final Widget child;

  @override
  State<PickToggle> createState() => _PickToggleState();
}

class _PickToggleState extends State<PickToggle> with SingleTickerProviderStateMixin {
  // Kept at its length with reduced motion, which asks for the fade.
  late final _leave = AnimationController(
    vsync: this,
    duration: noteRemoveTime,
    animationBehavior: AnimationBehavior.preserve,
    value: widget.going ? 1 : 0,
  );
  late final _left = CurvedAnimation(parent: _leave, curve: AtMotion.easeOut);
  late final _opacity = ReverseAnimation(_left);
  late final _scale = Tween<double>(begin: 1, end: 0.95).animate(_left);

  @override
  void didUpdateWidget(PickToggle old) {
    super.didUpdateWidget(old);
    if (widget.going == old.going) return;
    if (widget.going) {
      _leave.forward();
    } else {
      _leave.value = 0;
    }
  }

  @override
  void dispose() {
    _left.dispose();
    _leave.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    final face = still
        ? GestureDetector(behavior: HitTestBehavior.opaque, onTap: widget.onPick, child: widget.child)
        : Pressable(onTap: widget.onPick, child: widget.child);
    return FadeTransition(
      opacity: _opacity,
      child: ScaleTransition(
        scale: still ? const AlwaysStoppedAnimation(1) : _scale,
        child: FocusRing(
          onActivate: widget.onPick,
          child: Semantics(
            button: true,
            selected: widget.selected,
            label: widget.label,
            onTap: widget.onPick,
            excludeSemantics: true,
            child: face,
          ),
        ),
      ),
    );
  }
}

/// `▶ 0:12` on a video tile.
class DurationBadge extends StatelessWidget {
  const DurationBadge({required this.seconds, super.key});

  final int seconds;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        color: const Color(0xB8141414),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Glyph(GlyphShape.play, size: 10, color: AtColors.paper),
            const SizedBox(width: 4),
            Lbl(mediaClock(seconds), color: AtColors.paper),
          ],
        ),
      );
}

/// A preview this phone has not got yet is asked of the host, and [builder]
/// alone runs again when it lands.
class _Previewed extends StatefulWidget {
  const _Previewed({required this.media, required this.builder});

  final List<Media> media;
  final WidgetBuilder builder;

  @override
  State<_Previewed> createState() => _PreviewedState();
}

class _PreviewedState extends State<_Previewed> {
  late List<String> _ids = _visualIds(widget.media);
  late Listenable _arrivals = mediaPreviews.watching(_ids);

  static List<String> _visualIds(List<Media> media) => [
        for (final item in media)
          if (item.kind != MediaKind.file) item.id,
      ];

  @override
  void initState() {
    super.initState();
    mediaPreviews.want(_ids);
  }

  @override
  void didUpdateWidget(_Previewed old) {
    super.didUpdateWidget(old);
    final ids = _visualIds(widget.media);
    if (listEquals(ids, _ids)) return;
    _ids = ids;
    _arrivals = mediaPreviews.watching(ids);
    mediaPreviews.want(ids);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: _arrivals,
        builder: (context, _) => widget.builder(context),
      );
}

/// Four photos or more fold into a stack; the rest, videos among them, tile.
({List<Media> stacked, List<Media> tiled}) _arranged(List<Media> media) {
  final visuals = [
    for (final item in media)
      if (item.kind != MediaKind.file) item,
  ];
  final photos = [
    for (final item in visuals)
      if (item.kind == MediaKind.photo) item,
  ];
  if (photos.length <= 3) return (stacked: const [], tiled: visuals);
  return (
    stacked: photos,
    tiled: [
      for (final item in visuals)
        if (item.kind == MediaKind.video) item,
    ],
  );
}

const _stackToGrid = 10.0;

/// The media above a message's text.
class MessageMedia extends StatelessWidget {
  const MessageMedia({required this.media, super.key});

  final List<Media> media;

  @override
  Widget build(BuildContext context) => _Previewed(media: media, builder: (context) => _drawn(media));
}

Widget _drawn(List<Media> media) {
  final (:stacked, :tiled) = _arranged(media);
  final files = media.where((item) => item.kind == MediaKind.file);
  final Widget pictures;
  if (stacked.isNotEmpty) {
    pictures = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _PhotoStack(
          key: ValueKey(stacked.map((photo) => photo.id).join('/')),
          photos: stacked,
        ),
        if (tiled.isNotEmpty) ...[
          const SizedBox(height: _stackToGrid),
          _MediaGrid(tiled),
        ],
      ],
    );
  } else {
    pictures = _MediaGrid(tiled);
  }
  if (files.isEmpty) return pictures;
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: [
      if (stacked.isNotEmpty || tiled.isNotEmpty) ...[pictures, const SizedBox(height: _stackToGrid)],
      for (final item in files)
        Padding(
          padding: const EdgeInsets.only(bottom: 2),
          child: _FileRow(item),
        ),
    ],
  );
}

/// A canvas note's photos and videos, as zen tiles them but at a height known
/// before any preview lands. A note can't grow under its neighbours, so its
/// stack opens the viewer where zen's fans out. While the note is typed all of
/// them lie out as the grid and none opens; with [picks] a tap picks one.
/// Files are not drawn here.
class NoteMedia extends StatelessWidget {
  const NoteMedia({required this.media, this.typing = false, this.picks, super.key});

  final List<Media> media;
  final bool typing;
  final NotePicks? picks;

  static const _loneRatio = 4 / 3;

  static ({List<Media> stacked, List<Media> tiled}) _laid(List<Media> media, bool typing) => typing
      ? (
          stacked: const [],
          tiled: [
            for (final item in media)
              if (item.kind != MediaKind.file) item,
          ],
        )
      : _arranged(media);

  /// What [media] takes at [width]; zero when none of it is a photo or video.
  static double heightFor(List<Media> media, double width, {bool typing = false}) {
    final (:stacked, :tiled) = _laid(media, typing);
    final grid = _MediaGrid.heightFor(tiled.length, width, _loneRatio);
    if (stacked.isEmpty) return grid;
    return AtSizes.btnH + (tiled.isEmpty ? 0 : _stackToGrid + grid);
  }

  @override
  Widget build(BuildContext context) => _Previewed(
        media: media,
        builder: (context) {
          final (:stacked, :tiled) = _laid(media, typing);
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (stacked.isNotEmpty)
                SizedBox(
                  height: AtSizes.btnH,
                  child: _ClosedStack(
                    photos: stacked,
                    onOpen: () => showPhotoViewer(context, [for (final photo in stacked) mediaPreviews[photo.id]], 0),
                  ),
                ),
              if (stacked.isNotEmpty && tiled.isNotEmpty) const SizedBox(height: _stackToGrid),
              if (tiled.isNotEmpty)
                _MediaGrid(tiled, loneRatio: _loneRatio, opens: !typing, picks: picks),
            ],
          );
        },
      );
}

class _MediaGrid extends StatelessWidget {
  const _MediaGrid(this.items, {this.reveal, this.loneRatio, this.opens = true, this.picks});

  final List<Media> items;
  final Animation<double>? reveal;

  /// A lone item's shape, cropped to it; null shows it whole, in its own.
  final double? loneRatio;

  /// Whether a tap on a photo opens the viewer.
  final bool opens;
  final NotePicks? picks;

  static const _gap = 2.0;

  static int _columns(int count) => math.min(count, 3);

  static double _side(int columns, double width) => math.max(0.0, (width - _gap * (columns - 1)) / columns);

  static double heightFor(int count, double width, double loneRatio) {
    if (count == 0) return 0;
    if (count == 1) return width / loneRatio;
    final columns = _columns(count);
    final rows = (count / columns).ceil();
    return rows * _side(columns, width) + (rows - 1) * _gap;
  }

  @override
  Widget build(BuildContext context) {
    if (items.isEmpty) return const SizedBox.shrink();
    final photos = [
      for (final item in items)
        if (item.kind == MediaKind.photo) mediaPreviews[item.id],
    ];
    var photoIndex = 0;
    final tiles = [
      for (final item in items)
        _tile(
          context,
          item,
          photos,
          item.kind == MediaKind.photo ? photoIndex++ : null,
        ),
    ];
    if (items.length == 1) {
      if (loneRatio case final ratio?) {
        return _ringed(AspectRatio(aspectRatio: ratio, child: tiles.single));
      }
      final preview = mediaPreviews[items.single.id];
      final ratio = preview == null || preview.height <= 0 || preview.width <= 0
          ? 1.0
          : preview.width / preview.height;
      return ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 360),
        child: AspectRatio(aspectRatio: ratio, child: tiles.single),
      );
    }
    return _ringed(LayoutBuilder(
      builder: (context, constraints) {
        final side = _side(_columns(items.length), constraints.maxWidth);
        return Wrap(
          spacing: _gap,
          runSpacing: _gap,
          children: [
            for (var i = 0; i < tiles.length; i++)
              SizedBox.square(
                // What closes up after a removal takes none of the removed
                // one's fade.
                key: picks == null ? null : ObjectKey(items[i]),
                dimension: side,
                child: reveal == null
                    ? tiles[i]
                    : _PhotoReveal(
                        index: i,
                        progress: reveal!,
                        child: tiles[i],
                      ),
              ),
          ],
        );
      },
    ));
  }

  /// A grid that can be picked from stays under one painter, ringed or not, so
  /// its tiles keep their state and what is leaving is seen to go.
  Widget _ringed(Widget grid) {
    final picks = this.picks;
    if (picks == null) return grid;
    final at = identical(picks.going, picks.marked) ? -1 : items.indexWhere((item) => identical(item, picks.marked));
    final columns = _columns(items.length);
    return CustomPaint(
      foregroundPainter: at < 0
          ? null
          : _PickRing((size) {
              if (items.length == 1) return Offset.zero & size;
              final side = _side(columns, size.width);
              return Offset((at % columns) * (side + _gap), (at ~/ columns) * (side + _gap)) & Size.square(side);
            }),
      child: grid,
    );
  }

  Widget _tile(
    BuildContext context,
    Media item,
    List<MediaPreview?> photos,
    int? photoIndex,
  ) {
    final preview = mediaPreviews[item.id];
    final tile = MediaTile(
      kind: item.kind,
      bytes: preview?.bytes,
      seconds: preview?.seconds,
      fit: items.length == 1 && loneRatio == null ? BoxFit.contain : BoxFit.cover,
      small: loneRatio != null,
    );
    if (opens && photoIndex != null && preview != null && preview.bytes.isNotEmpty) {
      final label = photos.length == 1
          ? 'Open photo'
          : 'Open photo ${photoIndex + 1} of ${photos.length}';
      return _AttachmentButton(
        label: label,
        onPressed: () => showPhotoViewer(context, photos, photoIndex),
        child: tile,
      );
    }
    final word = item.kind == MediaKind.video ? 'Video' : 'Photo';
    final picks = this.picks;
    if (picks == null) return Semantics(image: true, label: word, child: tile);
    return PickToggle(
      label: '$word ${items.indexOf(item) + 1} of ${items.length}',
      selected: identical(picks.marked, item),
      going: identical(picks.going, item),
      onPick: () => picks.pick(item),
      child: tile,
    );
  }
}

/// The ring on the picked tile: 2px of accent on a 2px gap of the note's ink,
/// painted over the whole grid so the tiles beside it do not cover it.
class _PickRing extends CustomPainter {
  _PickRing(this.rect);

  final Rect Function(Size size) rect;

  @override
  void paint(Canvas canvas, Size size) {
    for (final (out, color) in [(1.0, AtColors.ink), (3.0, AtColors.accText)]) {
      canvas.drawRect(
        rect(size).inflate(out),
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
    }
  }

  @override
  bool shouldRepaint(_PickRing old) => true;
}

/// The photo stack's face: [child] on an ink bar a button tall at least.
class _StackFace extends StatelessWidget {
  const _StackFace({required this.child});

  final Widget child;

  static const previewGap = 10.0;

  @override
  Widget build(BuildContext context) => ColoredBox(
        color: AtColors.ink2,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: AtSizes.btnH),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: AtSpace.space2),
            child: child,
          ),
        ),
      );
}

/// The stack that never fans out. On a narrow note its previews close up, so
/// the count beside them stays whole.
class _ClosedStack extends StatelessWidget {
  const _ClosedStack({required this.photos, required this.onOpen});

  final List<Media> photos;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final label = '${photos.length} photos';
    final counted = TextPainter(
      text: TextSpan(text: label, style: AtText.label),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
      maxLines: 1,
    )..layout();
    final count = counted.width.ceilToDouble();
    counted.dispose();
    return _AttachmentButton(
      label: label,
      onPressed: onOpen,
      child: _StackFace(
        child: LayoutBuilder(
          builder: (context, constraints) => Row(
            children: [
              _StackPreview(
                photos: photos.take(3),
                width: (constraints.maxWidth - _StackFace.previewGap - count)
                    .clamp(_StackPreview.tile, _StackPreview.fanned),
              ),
              const SizedBox(width: _StackFace.previewGap),
              Expanded(child: Lbl(label, color: AtColors.paper)),
            ],
          ),
        ),
      ),
    );
  }
}

class _PhotoStack extends StatefulWidget {
  const _PhotoStack({required this.photos, super.key});

  final List<Media> photos;

  @override
  State<_PhotoStack> createState() => _PhotoStackState();
}

class _PhotoStackState extends State<_PhotoStack>
    with SingleTickerProviderStateMixin {
  late final _controller = AnimationController(
    vsync: this,
    duration: AtMotion.tEnter,
    reverseDuration: AtMotion.tClose,
  )..addStatusListener(_settled);
  late final _size = CurvedAnimation(
    parent: _controller,
    curve: AtMotion.easeOut,
    reverseCurve: AtMotion.reverseEaseOut,
  );
  late final _peek = ReverseAnimation(_size);
  late final _chevron = Tween<double>(begin: 0, end: .5).animate(_size);
  bool _expanded = false;

  void _settled(AnimationStatus status) {
    if (status == AnimationStatus.dismissed && !_expanded && mounted) {
      setState(() {});
    }
  }

  void _toggle({bool animate = true}) {
    setState(() => _expanded = !_expanded);
    if (!animate || MediaQuery.disableAnimationsOf(context)) {
      _controller.value = _expanded ? 1 : 0;
    } else if (_expanded) {
      _controller.forward();
    } else {
      _controller.reverse();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_controller.isAnimating && MediaQuery.disableAnimationsOf(context)) {
      _controller.value = _expanded ? 1 : 0;
    }
  }

  @override
  void dispose() {
    _controller.removeStatusListener(_settled);
    _size.dispose();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final label = '${widget.photos.length} photos';
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _AttachmentButton(
          label: label,
          expanded: _expanded,
          onPressed: _toggle,
          onActivate: () => _toggle(animate: false),
          child: _StackFace(
            child: Row(
              children: [
                SizeTransition(
                  axis: Axis.horizontal,
                  alignment: Alignment.centerLeft,
                  sizeFactor: _peek,
                  child: FadeTransition(
                    opacity: _peek,
                    child: Padding(
                      padding: const EdgeInsets.only(right: _StackFace.previewGap),
                      child: _StackPreview(photos: widget.photos.take(3)),
                    ),
                  ),
                ),
                Expanded(child: Lbl(label, color: AtColors.paper)),
                RotationTransition(
                  turns: _chevron,
                  child: Glyph(
                    GlyphShape.chevronDown,
                    size: 17,
                    color: AtColors.paper,
                  ),
                ),
              ],
            ),
          ),
        ),
        if (_expanded || !_controller.isDismissed)
          ExcludeFocus(
            excluding: !_expanded,
            child: ExcludeSemantics(
              excluding: !_expanded,
              child: IgnorePointer(
                ignoring: !_expanded,
                child: SizeTransition(
                  alignment: Alignment.topCenter,
                  sizeFactor: _size,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: _MediaGrid(widget.photos, reveal: _controller),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _StackPreview extends StatelessWidget {
  const _StackPreview({required this.photos, this.width = fanned});

  final Iterable<Media> photos;

  /// From [tile], the three on one another, to [fanned].
  final double width;

  static const tile = 38.0;
  static const fanned = 78.0;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: width,
    height: 36,
    child: Stack(
      children: [
        for (final (index, photo) in photos.indexed)
          Positioned(
            left: index * (width - tile) / 2,
            width: tile,
            top: 0,
            bottom: 0,
            child: DecoratedBox(
              decoration: BoxDecoration(
                border: Border.all(color: AtColors.ink),
              ),
              position: DecorationPosition.foreground,
              child: MediaTile(
                kind: MediaKind.photo,
                bytes: mediaPreviews[photo.id]?.bytes,
              ),
            ),
          ),
      ],
    ),
  );
}

class _PhotoReveal extends StatelessWidget {
  const _PhotoReveal({
    required this.index,
    required this.progress,
    required this.child,
  });

  final int index;
  final Animation<double> progress;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    // Cap the stagger after one row so a large attachment set reveals within the same budget.
    final delay = math.min(index, 2) * AtMotion.tStagger.inMilliseconds;
    final duration = AtMotion.tEnter.inMilliseconds;
    final curve = Interval(
      delay / duration,
      (delay + AtMotion.tFade.inMilliseconds) / duration,
      curve: AtMotion.easeOut,
    );
    return AnimatedBuilder(
      animation: progress,
      child: child,
      builder: (context, child) {
        final t = curve.transform(progress.value);
        return Opacity(
          opacity: t,
          child: Transform.translate(
            offset: Offset(0, -8 * (1 - t)),
            child: Transform.scale(scale: .96 + .04 * t, child: child),
          ),
        );
      },
    );
  }
}

class _AttachmentButton extends StatefulWidget {
  const _AttachmentButton({
    required this.label,
    required this.onPressed,
    required this.child,
    this.expanded,
    this.onActivate,
  });

  final String label;
  final bool? expanded;
  final VoidCallback onPressed;
  final VoidCallback? onActivate;
  final Widget child;

  @override
  State<_AttachmentButton> createState() => _AttachmentButtonState();
}

class _AttachmentButtonState extends State<_AttachmentButton> {
  bool _highlight = false;

  @override
  Widget build(BuildContext context) {
    final face = DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: _highlight
          ? BoxDecoration(border: Border.all(color: AtColors.paper, width: 2))
          : const BoxDecoration(),
      child: widget.child,
    );
    return FocusableActionDetector(
      onShowFocusHighlight: (highlight) =>
          setState(() => _highlight = highlight),
      actions: {
        ActivateIntent: CallbackAction<ActivateIntent>(
          onInvoke: (_) {
            (widget.onActivate ?? widget.onPressed)();
            return null;
          },
        ),
      },
      child: Semantics(
        button: true,
        expanded: widget.expanded,
        label: widget.label,
        onTap: widget.onActivate ?? widget.onPressed,
        excludeSemantics: true,
        child: MediaQuery.disableAnimationsOf(context)
            ? GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: widget.onPressed,
                child: face,
              )
            : Pressable(onTap: widget.onPressed, child: face),
      ),
    );
  }
}

/// What stands in for a preview that is not here. A narrow tile at large text
/// draws it smaller rather than cut.
class _Word extends StatelessWidget {
  const _Word(this.kind);

  final MediaKind kind;

  @override
  Widget build(BuildContext context) => Center(
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Lbl(kind == MediaKind.video ? 'video' : 'photo', color: AtColors.muInv),
        ),
      );
}

/// A file in the message box, as tall as a thumbnail and wider: its type and
/// size in mono, then its name on up to two lines.
class FileTile extends StatelessWidget {
  const FileTile({required this.file, required this.ext, super.key});

  final FileInfo file;
  final String ext;

  static const _side = 72.0;
  static const _gap = 4.0;

  /// The padding and hairline above and below the words.
  static const _frame = 18.0;

  static TextStyle get _name => AtText.small.copyWith(fontSize: 13, height: 1.3, color: AtColors.ink);

  static double _wordsHeight(TextScaler scaler, int nameLines) {
    double line(TextStyle style) {
      final painter = TextPainter(text: TextSpan(text: ' ', style: style), textDirection: TextDirection.ltr, textScaler: scaler);
      final height = painter.preferredLineHeight;
      painter.dispose();
      return height;
    }

    return _frame + line(AtText.label) + _gap + nameLines * line(_name);
  }

  /// Two lines of name where a thumbnail's height holds them; large text keeps
  /// one, and the tile grows to hold it whole.
  static int _nameLines(TextScaler scaler) => _wordsHeight(scaler, 2) <= _side ? 2 : 1;

  static double heightFor(TextScaler scaler) => math.max(_side, _wordsHeight(scaler, _nameLines(scaler)).ceilToDouble());

  @override
  Widget build(BuildContext context) => Semantics(
        container: true,
        label: 'File, ${file.name}, ${fileSize(file.bytes)}',
        excludeSemantics: true,
        child: Container(
          padding: const EdgeInsets.fromLTRB(10, 8, 26, 8),
          decoration: BoxDecoration(color: AtColors.paper, border: Border.all(color: AtColors.line)),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: ext.toUpperCase(),
                      style: TextStyle(color: AtColors.ink, fontWeight: FontWeight.w500),
                    ),
                    TextSpan(text: ' · ${fileSize(file.bytes)}'),
                  ],
                ),
                style: AtText.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: _gap),
              Expanded(
                child: Text(
                  file.name,
                  maxLines: _nameLines(MediaQuery.textScalerOf(context)),
                  overflow: TextOverflow.ellipsis,
                  style: _name,
                ),
              ),
            ],
          ),
        ),
      );
}

/// A file in a sent message: a hairline row with the file glyph, the name and the size.
class _FileRow extends StatelessWidget {
  const _FileRow(this.item);

  final Media item;

  @override
  Widget build(BuildContext context) {
    final file = item.file;
    final name = file?.name ?? item.id;
    final size = file == null ? '' : fileSize(file.bytes);
    return Semantics(
      container: true,
      label: 'File, $name${size.isEmpty ? '' : ', $size'}',
      excludeSemantics: true,
      child: Container(
        constraints: const BoxConstraints(minHeight: 44),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(border: Border.all(color: AtColors.muInv)),
        child: Row(
          children: [
            Glyph(GlyphShape.file, size: 18, color: AtColors.paper),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: AtText.small.copyWith(fontSize: 13, color: AtColors.paper),
              ),
            ),
            const SizedBox(width: 10),
            Text(size, style: AtText.label.copyWith(color: AtColors.muInv)),
          ],
        ),
      ),
    );
  }
}
