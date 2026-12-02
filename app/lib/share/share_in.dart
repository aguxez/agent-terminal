/// What other apps share into Redil (Android): the items the platform holds
/// until the board has them, and what each becomes as a note in the tray.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../proto/json.dart';
import '../proto/messages.dart';
import '../state/attach_files.dart';
import '../state/media.dart';
import '../state/paste_media.dart';

/// A shared file, copied into the app's own folder.
final class SharedFile {
  const SharedFile({required this.path, required this.name, required this.mime});

  factory SharedFile.fromJson(Map<String, Object?> m) =>
      SharedFile(path: jsonStr(m, 'path'), name: jsonStr(m, 'name'), mime: jsonStr(m, 'mime'));

  final String path;
  final String name;
  final String mime;
}

/// One share: text, links, files, or text with files.
final class SharedItem {
  const SharedItem({
    required this.id,
    this.text = '',
    this.subject = '',
    this.from,
    this.files = const [],
    this.unread = 0,
    this.fresh = false,
  });

  factory SharedItem.fromJson(Map<String, Object?> m) {
    final from = jsonStr(m, 'from');
    return SharedItem(
      id: jsonStr(m, 'id'),
      text: jsonStr(m, 'text'),
      subject: jsonStr(m, 'subject'),
      from: from.isEmpty ? null : from,
      files: jsonOptObjectList(m, 'files').map(SharedFile.fromJson).toList(growable: false),
      unread: jsonInt(m, 'unread'),
      fresh: m['fresh'] == true,
    );
  }

  final String id;
  final String text;
  final String subject;

  /// The sending app's label.
  final String? from;
  final List<SharedFile> files;

  /// Files the sender named that could not be copied.
  final int unread;

  /// Shared while this run of the app was up, so it is worth showing.
  final bool fresh;
}

/// The platform's list of held shares.
List<SharedItem> sharedItems(String json) =>
    jsonObjectList(jsonObject('{"items":$json}'), 'items').map(SharedItem.fromJson).toList(growable: false);

final _link = RegExp(r'^https?://\S+$');

/// The note's words: what was shared, under its title when it came with one.
String sharedText(SharedItem item) {
  final body = item.text.trim();
  final title = item.subject.trim();
  if (body.isEmpty || title.isEmpty || body.contains(title)) return body;
  return '$title\n$body';
}

BroughtIn sharedBrought(SharedItem item) => BroughtIn(
      kind: item.files.isNotEmpty
          ? BroughtKind.file
          : _link.hasMatch(item.text.trim())
              ? BroughtKind.link
              : BroughtKind.text,
      from: item.from,
    );

/// The shared files as a note carries them, with the files' limit: what is over
/// it is left behind and named.
Future<FilePick> sharedAttachments(SharedItem item, {PhotoPreview preview = photoPreview}) async {
  final attached = <Attachment>[];
  PickedFile? tooBig;
  for (final shared in item.files) {
    final file = File(shared.path);
    final size = await file.length();
    if (size > fileMax) {
      tooBig ??= PickedFile(name: shared.name, size: size, read: file.readAsBytes);
      continue;
    }
    final bytes = await file.readAsBytes();
    final made = (await pastedAttachment(shared.mime, bytes, preview: preview)).attached.single;
    final one = made.kind == MediaKind.file ? fileAttachment(name: shared.name, bytes: bytes, read: file.readAsBytes) : made;
    if (attached.every((held) => held.id != one.id)) attached.add(one);
  }
  return FilePick(attached: attached, tooBig: tooBig);
}

abstract interface class ShareSource {
  /// Every share the board does not have yet, oldest first.
  Future<List<SharedItem>> take();

  /// [id] is on the board: its copy can go.
  Future<void> done(String id);

  /// Fires when a new share is ready to be taken.
  Stream<void> get arrived;
}

final class PlatformShareSource implements ShareSource {
  PlatformShareSource() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'arrived') _arrived.add(null);
    });
  }

  static const _channel = MethodChannel('redil/share');
  final _arrived = StreamController<void>.broadcast();

  @override
  Stream<void> get arrived => _arrived.stream;

  @override
  Future<List<SharedItem>> take() async {
    try {
      final held = await _channel.invokeMethod<String>('take') ?? '[]';
      return sharedItems(held);
    } on Object catch (error) {
      debugPrint('reading what was shared failed: $error');
      return const [];
    }
  }

  @override
  Future<void> done(String id) async {
    try {
      await _channel.invokeMethod<void>('done', id);
    } on Object catch (error) {
      debugPrint('dropping a share failed: $error');
    }
  }
}
