/// Photos and videos picked for a message, and the previews this phone keeps
/// of them. No plugin types here: the media sheet turns what it picked into
/// [Attachment]s.
library;


import 'package:flutter/foundation.dart';

import '../proto/messages.dart';

/// What a message shows for one photo or video.
final class MediaPreview {
  const MediaPreview({
    required this.bytes,
    required this.width,
    required this.height,
    this.seconds,
    this.drawing,
  });

  /// An encoded image about a phone screen wide.
  final Uint8List bytes;

  /// The full frame's size, so a lone photo keeps its shape.
  final int width;
  final int height;

  /// A video's length.
  final int? seconds;

  /// Which of its note's drawings this is, for one drawn on this phone.
  final int? drawing;
}

/// A preview's full frame.
typedef PreviewSize = ({int width, int height});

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

  /// Made on a note's pad rather than picked.
  bool get drawn => preview?.drawing != null;

  Media get media => Media(id: id, kind: kind, file: file);
}

/// The previews this phone holds, by media id: what it picked this run, and
/// what the host sent for the rest (an agent's reply, a message from another
/// device, its own media after a restart). A row that shows an id listens to
/// that id alone ([watching]), so a preview arriving redraws only the rows that
/// show it. [want] says which ids a row needs; the ones with no preview are
/// asked for once per connection.
final class MediaPreviews {
  final Map<String, MediaPreview> _have = {};
  final Map<String, PreviewSize> _sizes = {};
  final Map<String, _Arrival> _arrivals = {};
  final Set<String> _wanted = {};
  final Set<String> _asked = {};

  /// Asks the host (or the disk) for [id]; false when nothing could be asked
  /// now, so the next connection asks again.
  bool Function(String id)? fetcher;

  MediaPreview? operator [](String id) => _have[id];

  bool containsKey(String id) => _have.containsKey(id);

  void operator []=(String id, MediaPreview preview) {
    _have[id] = preview;
    _wanted.remove(id);
    _arrivals[id]?.notify();
  }

  /// What the disk says [kept] previews measure, so a lone photo takes its
  /// shape before its picture is read.
  void sized(Map<String, PreviewSize> kept) {
    _sizes.addAll(kept);
    for (final id in kept.keys) {
      if (!_have.containsKey(id)) _arrivals[id]?.notify();
    }
  }

  /// Width over height of [id]'s full frame, if this phone knows it.
  double? ratioOf(String id) {
    final (:width, :height) = switch (_have[id]) {
      final preview? => (width: preview.width, height: preview.height),
      null => _sizes[id] ?? (width: 0, height: 0),
    };
    return width > 0 && height > 0 ? width / height : null;
  }

  /// Forgets every preview and tells the rows that showed one (another host).
  void clear() {
    _have.clear();
    _wanted.clear();
    _asked.clear();
    for (final arrival in _arrivals.values) {
      arrival.notify();
    }
  }

  /// A listenable that fires when any of [ids] gets its preview.
  Listenable watching(Iterable<String> ids) =>
      Listenable.merge([for (final id in ids) _arrivals.putIfAbsent(id, _Arrival.new)]);

  /// Rows that show [ids] need their previews: each without one is asked for
  /// once per connection.
  void want(Iterable<String> ids) {
    for (final id in ids) {
      if (_have.containsKey(id) || !isMediaId(id)) continue;
      _wanted.add(id);
      if (_asked.contains(id)) continue;
      if (fetcher?.call(id) ?? false) _asked.add(id);
    }
  }

  /// Drops an in-flight mark when the fetch could not reach the gateway yet,
  /// leaving [id] wanted so a later [want] or reconnect can ask again.
  void unask(String id) {
    _asked.remove(id);
  }

  /// The host said it has none: the tile stays plain and is not asked for
  /// again on this connection, but a new connection tries once more.
  void failed(String id) {
    _asked.add(id);
  }

  /// A new connection: ask again for what rows still show without a preview.
  void reconnected() {
    _asked.clear();
    for (final id in [..._wanted]) {
      if (fetcher?.call(id) ?? false) _asked.add(id);
    }
  }
}

final class _Arrival extends ChangeNotifier {
  void notify() => notifyListeners();
}

final MediaPreviews mediaPreviews = MediaPreviews();

final _mediaId = RegExp(r'^[0-9a-f]{64}$');

/// A media id as the host names one (`is_media_id`): lowercase hex SHA-256.
/// A failed send names its photos with an empty id, which has no preview.
bool isMediaId(String id) => _mediaId.hasMatch(id);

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
