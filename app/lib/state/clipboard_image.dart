/// Reads an image from the desktop clipboard over the `redil/clipboard`
/// channel, so Cmd+V / Ctrl+V can attach copied screenshots and photos.
library;

import 'package:flutter/services.dart';

/// An image read from the system clipboard.
final class ClipboardImage {
  const ClipboardImage({required this.mimeType, required this.bytes});

  final String mimeType;
  final Uint8List bytes;
}

typedef ClipboardImageReader = Future<ClipboardImage?> Function();

const _channel = MethodChannel('redil/clipboard');

/// Reads an image from the desktop clipboard, or returns null when there is
/// none, the platform has no handler, or the payload is invalid.
Future<ClipboardImage?> readClipboardImage() async {
  final Object? raw;
  try {
    raw = await _channel.invokeMethod<Object?>('readImage');
  } on MissingPluginException {
    return null;
  } on PlatformException {
    return null;
  }
  if (raw is! Map<Object?, Object?>) return null;
  final mime = raw['mimeType'];
  final bytes = raw['bytes'];
  if (mime is! String || mime.isEmpty || bytes is! Uint8List || bytes.isEmpty) {
    return null;
  }
  return ClipboardImage(mimeType: mime, bytes: bytes);
}
