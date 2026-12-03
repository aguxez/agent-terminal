/// Previews the host sent, kept on disk by media id so a restart does not
/// fetch them again. Bounded: the least recently used go first.
library;

import 'dart:convert';
import 'dart:io';

import 'media.dart';

/// Where the phone keeps previews between runs.
abstract interface class PreviewCache {
  Future<MediaPreview?> read(String id);
  Future<void> write(String id, MediaPreview preview);

  /// The full frame of every preview kept, by id: small enough to read at
  /// start, before any row asks for the pictures themselves.
  Future<Map<String, PreviewSize>> sizes();
}

/// The most the cache holds, in bytes.
const previewCacheMax = 200 * 1000 * 1000;

final class DiskPreviewCache implements PreviewCache {
  DiskPreviewCache(this._root, {this.limit = previewCacheMax});

  final Future<Directory> Function() _root;
  final int limit;

  Future<File> _file(String id, String ext) async => File('${(await _root()).path}/$id.$ext');

  @override
  Future<MediaPreview?> read(String id) async {
    if (!isMediaId(id)) return null;
    try {
      final jpeg = await _file(id, 'jpg');
      final facts = await _file(id, 'json');
      if (!await jpeg.exists() || !await facts.exists()) return null;
      final json = jsonDecode(await facts.readAsString());
      if (json is! Map<String, Object?>) return null;
      final width = json['width'];
      final height = json['height'];
      final seconds = json['seconds'];
      final drawing = json['drawing'];
      if (width is! int || height is! int || seconds is! int? || drawing is! int?) return null;
      final bytes = await jpeg.readAsBytes();
      if (bytes.isEmpty) return null;
      final now = DateTime.now();
      await jpeg.setLastModified(now);
      return MediaPreview(bytes: bytes, width: width, height: height, seconds: seconds, drawing: drawing);
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  @override
  Future<Map<String, PreviewSize>> sizes() async {
    final kept = <String, PreviewSize>{};
    try {
      final folder = await _root();
      if (!await folder.exists()) return kept;
      await for (final entry in folder.list()) {
        if (entry is! File || !entry.path.endsWith('.json')) continue;
        final id = entry.uri.pathSegments.last.split('.').first;
        if (!isMediaId(id)) continue;
        try {
          final json = jsonDecode(await entry.readAsString());
          if (json case {'width': final int width, 'height': final int height}) {
            kept[id] = (width: width, height: height);
          }
        } on FormatException {
          continue;
        }
      }
    } on FileSystemException {
      return kept;
    }
    return kept;
  }

  @override
  Future<void> write(String id, MediaPreview preview) async {
    if (!isMediaId(id)) return;
    try {
      final folder = await _root();
      await folder.create(recursive: true);
      await (await _file(id, 'json')).writeAsString(
        jsonEncode({
          'width': preview.width,
          'height': preview.height,
          'seconds': ?preview.seconds,
          'drawing': ?preview.drawing,
        }),
      );
      await (await _file(id, 'jpg')).writeAsBytes(preview.bytes, flush: true);
      await _trim(folder);
    } on FileSystemException {
      return;
    }
  }

  Future<void> _trim(Directory folder) async {
    final photos = <(File, FileStat)>[];
    var total = 0;
    await for (final entry in folder.list()) {
      if (entry is! File || !entry.path.endsWith('.jpg')) continue;
      final stat = await entry.stat();
      photos.add((entry, stat));
      total += stat.size;
    }
    if (total <= limit) return;
    photos.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
    for (final (file, stat) in photos) {
      if (total <= limit) break;
      total -= stat.size;
      await file.delete();
      final facts = File('${file.path.substring(0, file.path.length - 4)}.json');
      if (await facts.exists()) await facts.delete();
    }
  }
}
