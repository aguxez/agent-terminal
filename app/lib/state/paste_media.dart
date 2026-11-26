/// What the keyboard pastes into the box (a copied photo, a GIF, a sticker, a
/// clip), made into the attachment a pick would have made. No plugin types
/// here: the box hands over the content type and the bytes.
library;

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';

import '../proto/messages.dart';
import 'attach_files.dart';
import 'media.dart';

/// The types the box tells the keyboard it takes. Photos and videos are the
/// extensions the host keeps as media (`UPLOAD_EXTENSIONS`); the rest are
/// common things a keyboard hands over, which go up as files.
const pasteMimeTypes = [
  'image/png',
  'image/jpeg',
  'image/gif',
  'image/webp',
  'image/heic',
  'video/mp4',
  'video/webm',
  'video/quicktime',
  'video/3gpp',
  'video/x-matroska',
  'application/pdf',
  'text/plain',
];

const _photoExts = {
  'image/png': 'png',
  'image/jpeg': 'jpg',
  'image/jpg': 'jpg',
  'image/gif': 'gif',
  'image/webp': 'webp',
  'image/heic': 'heic',
};

const _videoExts = {
  'video/mp4': 'mp4',
  'video/webm': 'webm',
  'video/quicktime': 'mov',
  'video/3gpp': '3gp',
  'video/x-matroska': 'mkv',
};

const _fileExts = {'application/pdf': 'pdf', 'text/plain': 'txt'};

/// The tile a pasted photo shows, or null when the phone can't read it.
typedef PhotoPreview = Future<MediaPreview?> Function(Uint8List bytes);

/// What one paste became: the attachment, or, past [fileMax], the paste as the
/// file note names it. Everything pasted shares the files' limit and note, so
/// a paste says nothing new.
Future<FilePick> pastedAttachment(String mimeType, Uint8List bytes, {PhotoPreview preview = photoPreview}) async {
  final mime = mimeType.split(';').first.trim().toLowerCase();
  final photo = _photoExts[mime];
  final video = _videoExts[mime];
  final ext = photo ?? video ?? _fileExts[mime] ?? 'bin';
  final name = 'pasted.$ext';
  if (bytes.length > fileMax) {
    return FilePick(
      attached: const [],
      tooBig: PickedFile(name: name, size: bytes.length, read: () async => bytes),
    );
  }
  final id = sha256.convert(bytes).toString();
  if (video != null) {
    return FilePick(attached: [
      Attachment(id: id, ext: video, kind: MediaKind.video, size: bytes.length, read: () async => bytes),
    ]);
  }
  // A photo the phone can't decode can't have a tile, so it goes up as a file.
  final tile = photo == null ? null : await preview(bytes);
  if (photo != null && tile != null) {
    return FilePick(attached: [
      Attachment(
        id: id,
        ext: photo,
        kind: MediaKind.photo,
        size: bytes.length,
        read: () async => bytes,
        preview: tile,
      ),
    ]);
  }
  return FilePick(attached: [fileAttachment(name: name, bytes: bytes)]);
}

/// The longest side a pasted photo's tile is drawn from, as the media sheet's
/// previews: a full screenshot held for every row that shows it is too much.
const _previewSide = 720;

/// Reads the photo's size from its header and, when it is larger than a
/// preview, draws it down to one (a PNG; the tile takes any image).
Future<MediaPreview?> photoPreview(Uint8List bytes) async {
  ui.ImmutableBuffer? buffer;
  ui.ImageDescriptor? descriptor;
  ui.Codec? codec;
  try {
    buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    descriptor = await ui.ImageDescriptor.encoded(buffer);
    final width = descriptor.width;
    final height = descriptor.height;
    if (width <= 0 || height <= 0) return null;
    final long = width > height ? width : height;
    if (long <= _previewSide) return MediaPreview(bytes: bytes, width: width, height: height);
    final scale = _previewSide / long;
    codec = await descriptor.instantiateCodec(
      targetWidth: (width * scale).round(),
      targetHeight: (height * scale).round(),
    );
    final frame = await codec.getNextFrame();
    final png = await frame.image.toByteData(format: ui.ImageByteFormat.png);
    frame.image.dispose();
    if (png == null) return null;
    return MediaPreview(bytes: png.buffer.asUint8List(), width: width, height: height);
  } on Object {
    return null;
  } finally {
    codec?.dispose();
    descriptor?.dispose();
    buffer?.dispose();
  }
}
