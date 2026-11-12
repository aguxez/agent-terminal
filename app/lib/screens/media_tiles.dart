/// Photos and videos as tiles: in a sent message and in the media sheet.
library;

import 'dart:typed_data';

import 'package:flutter/widgets.dart';

import '../design/style.dart';
import '../design/tokens.dart';
import '../proto/messages.dart';
import '../state/media.dart';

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
          if (image != null)
            Image.memory(image, fit: fit, gaplessPlayback: true, width: double.infinity, height: double.infinity)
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
            const Glyph(GlyphShape.play, size: 10, color: AtColors.paper),
            const SizedBox(width: 4),
            Lbl(mediaClock(seconds), color: AtColors.paper),
          ],
        ),
      );
}

/// The media above a message's text: the full frame when alone, a square
/// grid of two or three columns when several.
class MessageMedia extends StatelessWidget {
  const MessageMedia({required this.media, super.key});

  final List<Media> media;

  static const _gap = 2.0;

  @override
  Widget build(BuildContext context) {
    if (media.length == 1) {
      final item = media.single;
      final preview = mediaPreviews[item.id];
      final ratio = preview == null || preview.height == 0 ? 1.0 : preview.width / preview.height;
      return ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 360),
        child: AspectRatio(
          aspectRatio: ratio,
          child: _tile(item, preview, BoxFit.contain),
        ),
      );
    }
    final columns = media.length >= 3 ? 3 : 2;
    return LayoutBuilder(
      builder: (context, constraints) {
        final side = (constraints.maxWidth - _gap * (columns - 1)) / columns;
        return Wrap(
          spacing: _gap,
          runSpacing: _gap,
          children: [
            for (final item in media)
              SizedBox.square(dimension: side, child: _tile(item, mediaPreviews[item.id], BoxFit.cover)),
          ],
        );
      },
    );
  }

  Widget _tile(Media item, MediaPreview? preview, BoxFit fit) => Semantics(
        image: true,
        label: item.kind == MediaKind.video ? 'Video' : 'Photo',
        child: MediaTile(kind: item.kind, bytes: preview?.bytes, seconds: preview?.seconds, fit: fit),
      );
}
