/// Photos and videos as tiles: in a sent message and in the media sheet.
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/media.dart';
import 'photo_viewer.dart';

/// A square crop, or the full frame for a lone photo. Media this phone has no
/// preview of (sent from elsewhere, or before a restart) is a plain ink tile.
class MediaTile extends StatelessWidget {
  const MediaTile({
    required this.kind,
    this.bytes,
    this.seconds,
    this.fit = BoxFit.cover,
    super.key,
  });

  final MediaKind kind;
  final Uint8List? bytes;
  final int? seconds;
  final BoxFit fit;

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
                  Center(child: Lbl(kind == MediaKind.video ? 'video' : 'photo', color: AtColors.muInv)),
            )
          else
            Center(child: Lbl(kind == MediaKind.video ? 'video' : 'photo', color: AtColors.muInv)),
          if (kind == MediaKind.video && seconds != null)
            Positioned(left: 6, bottom: 6, child: DurationBadge(seconds: seconds!)),
        ],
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

/// The media above a message's text. Only photos go in the photo stack. A
/// preview this phone has not got yet is asked of the host, and the tiles
/// swap in their picture when it lands: this block alone redraws.
class MessageMedia extends StatefulWidget {
  const MessageMedia({required this.media, super.key});

  final List<Media> media;

  @override
  State<MessageMedia> createState() => _MessageMediaState();
}

class _MessageMediaState extends State<MessageMedia> {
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
  void didUpdateWidget(MessageMedia old) {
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
        builder: (context, _) => _drawn(widget.media),
      );
}

Widget _drawn(List<Media> media) {
  final visuals = media.where((item) => item.kind != MediaKind.file).toList();
  final photos = visuals.where((item) => item.kind == MediaKind.photo).toList();
  final files = media.where((item) => item.kind == MediaKind.file);
  final Widget pictures;
  if (photos.length > 3) {
    final videos = visuals.where((item) => item.kind == MediaKind.video).toList();
    pictures = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _PhotoStack(
          key: ValueKey(photos.map((photo) => photo.id).join('/')),
          photos: photos,
        ),
        if (videos.isNotEmpty) ...[
          const SizedBox(height: 10),
          _MediaGrid(videos),
        ],
      ],
    );
  } else {
    pictures = _MediaGrid(visuals);
  }
  if (files.isEmpty) return pictures;
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: [
      if (visuals.isNotEmpty) ...[pictures, const SizedBox(height: 10)],
      for (final item in files)
        Padding(
          padding: const EdgeInsets.only(bottom: 2),
          child: _FileRow(item),
        ),
    ],
  );
}

class _MediaGrid extends StatelessWidget {
  const _MediaGrid(this.items, {this.reveal});

  final List<Media> items;
  final Animation<double>? reveal;

  static const _gap = 2.0;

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
      final preview = mediaPreviews[items.single.id];
      final ratio = preview == null || preview.height <= 0 || preview.width <= 0
          ? 1.0
          : preview.width / preview.height;
      return ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 360),
        child: AspectRatio(aspectRatio: ratio, child: tiles.single),
      );
    }
    final columns = math.min(items.length, 3);
    return LayoutBuilder(
      builder: (context, constraints) {
        final side = math.max(
          0.0,
          (constraints.maxWidth - _gap * (columns - 1)) / columns,
        );
        return Wrap(
          spacing: _gap,
          runSpacing: _gap,
          children: [
            for (var i = 0; i < tiles.length; i++)
              SizedBox.square(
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
      fit: items.length == 1 ? BoxFit.contain : BoxFit.cover,
    );
    if (photoIndex != null && preview != null && preview.bytes.isNotEmpty) {
      final label = photos.length == 1
          ? 'Open photo'
          : 'Open photo ${photoIndex + 1} of ${photos.length}';
      return _AttachmentButton(
        label: label,
        onPressed: () => showPhotoViewer(context, photos, photoIndex),
        child: tile,
      );
    }
    return Semantics(
      image: true,
      label: item.kind == MediaKind.video ? 'Video' : 'Photo',
      child: tile,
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
          child: ColoredBox(
            color: AtColors.ink2,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: AtSizes.btnH),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: AtSpace.space2),
                child: Row(
                  children: [
                    SizeTransition(
                      axis: Axis.horizontal,
                      alignment: Alignment.centerLeft,
                      sizeFactor: _peek,
                      child: FadeTransition(
                        opacity: _peek,
                        child: Padding(
                          padding: const EdgeInsets.only(right: 10),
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
  const _StackPreview({required this.photos});

  final Iterable<Media> photos;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 78,
    height: 36,
    child: Stack(
      children: [
        for (final (index, photo) in photos.indexed)
          Positioned(
            left: index * 20,
            width: 38,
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

/// A file in the message box, as tall as a thumbnail and wider: its type and
/// size in mono, then its name on up to two lines.
class FileTile extends StatelessWidget {
  const FileTile({required this.file, required this.ext, super.key});

  final FileInfo file;
  final String ext;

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
              const SizedBox(height: 4),
              Expanded(
                child: Text(
                  file.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: AtText.small.copyWith(fontSize: 13, height: 1.3, color: AtColors.ink),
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
