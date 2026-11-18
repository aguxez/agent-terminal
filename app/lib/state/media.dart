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

/// A photo, video or file on its way to the host.
final class Attachment {
  const Attachment({
    required this.id,
    required this.ext,
    required this.kind,
    required this.size,
    required this.read,
    this.preview,
    this.assetId,
    this.file,
  });

  /// Lowercase hex SHA-256 of what [read] returns.
  final String id;
  final String ext;
  final MediaKind kind;

  /// Length of what [read] returns, in bytes.
  final int size;

  /// The bytes the host gets; a video is read again from disk on every try.
  final Future<Uint8List> Function() read;

  /// Null for a file: files show as a row, not a picture.
  final MediaPreview? preview;

  /// The gallery item it was made from, so the media sheet opens with it picked.
  final String? assetId;

  /// A file's name as the phone's picker gave it; null for photos and videos.
  final FileInfo? file;

  String get name => '$id.$ext';

  Media get media => Media(id: id, kind: kind, file: file);
}

/// Previews of what this phone picked, by media id, for this run of the app.
/// Media sent from elsewhere, or before a restart, shows as a plain tile.
final Map<String, MediaPreview> mediaPreviews = {};

/// Raw bytes per upload chunk, as the host's `UPLOAD_CHUNK`.
const uploadChunk = 192 * 1024;

/// The host refuses an upload past this size (`UPLOAD_MAX`).
const uploadMax = 64 * 1024 * 1024;

/// A file sent from the phone's files goes up to this size (`FILE_MAX`, decision AY).
const fileMax = 25000000;

/// `0:12`, `1:05`: a video's length on its tile.
String mediaClock(int seconds) => '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';

/// `48 KB`, `1.2 MB`, `61 MB`: decimal, one decimal under 10 MB, as the design.
String fileSize(int bytes) {
  if (bytes < 1000) return '$bytes B';
  if (bytes < 999500) return '${(bytes / 1000).round()} KB';
  final mb = bytes / 1000000;
  return mb < 9.95 ? '${mb.toStringAsFixed(1)} MB' : '${mb.round()} MB';
}
