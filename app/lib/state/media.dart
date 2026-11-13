/// Photos and videos picked for a message, and the previews this phone keeps
/// of them. No plugin types here: the media sheet turns what it picked into
/// [Attachment]s.
library;

import 'dart:typed_data';

import '../proto/messages.dart';

/// What a message shows for one photo or video.
final class MediaPreview {
  const MediaPreview({
    required this.bytes,
    required this.width,
    required this.height,
    this.seconds,
  });

  /// An encoded image (JPEG) about a phone screen wide.
  final Uint8List bytes;

  /// The full frame's size, so a lone photo keeps its shape.
  final int width;
  final int height;

  /// A video's length.
  final int? seconds;
}

/// A photo or video on its way to the host.
final class Attachment {
  const Attachment({
    required this.id,
    required this.ext,
    required this.kind,
    required this.size,
    required this.read,
    required this.preview,
    this.assetId,
  });

  /// Lowercase hex SHA-256 of what [read] returns.
  final String id;
  final String ext;
  final MediaKind kind;

  /// Length of what [read] returns, in bytes.
  final int size;

  /// The bytes the host gets; a video is read again from disk on every try.
  final Future<Uint8List> Function() read;
  final MediaPreview preview;

  /// The gallery item it was made from, so the media sheet opens with it picked.
  final String? assetId;

  String get name => '$id.$ext';

  Media get media => Media(id: id, kind: kind);
}

/// Previews of what this phone picked, by media id, for this run of the app.
/// Media sent from elsewhere, or before a restart, shows as a plain tile.
final Map<String, MediaPreview> mediaPreviews = {};

/// Raw bytes per upload chunk, as the host's `UPLOAD_CHUNK`.
const uploadChunk = 192 * 1024;

/// The host refuses an upload past this size (`UPLOAD_MAX`).
const uploadMax = 64 * 1024 * 1024;

/// `0:12`, `1:05`: a video's length on its tile.
String mediaClock(int seconds) => '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
