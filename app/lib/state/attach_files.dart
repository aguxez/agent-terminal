/// Files the phone's own picker handed back, made into attachments (Open
/// Design decision AY). No plugin types here: the attach menu turns what the
/// picker returned into [PickedFile]s.
library;

import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../proto/messages.dart';
import 'media.dart';

/// A file as the picker named it, and how to read it.
final class PickedFile {
  const PickedFile({required this.name, required this.size, required this.read});

  final String name;

  /// Length in bytes, known before reading so a file too big is never read.
  final int size;

  final Future<Uint8List> Function() read;
}

/// What a pick became: the files that fit, and the first one that did not.
final class FilePick {
  const FilePick({required this.attached, this.tooBig});

  final List<Attachment> attached;

  /// The first file over [fileMax]; the rest of the pick still lands.
  final PickedFile? tooBig;
}

Future<FilePick> attachFiles(List<PickedFile> picked) async {
  final attached = <Attachment>[];
  PickedFile? tooBig;
  for (final file in picked) {
    if (file.size > fileMax) {
      tooBig ??= file;
      continue;
    }
    attached.add(fileAttachment(name: file.name, bytes: await file.read(), read: file.read));
  }
  return FilePick(attached: attached, tooBig: tooBig);
}

/// The line for a file over [fileMax] (decision AY).
String tooBigNote(PickedFile big) =>
    '// ${big.name} is ${fileSize(big.size).replaceAll(' ', '\u00a0')} · limit ${fileMax ~/ 1000000}\u00a0MB';

/// The line for a file the phone could not read.
const unreadNote = '// that file could not be read · try again';

/// The attachment a picked file becomes: content-addressed like a photo, with
/// the name it was picked with kept for the box and the chat. With [read], the
/// bytes are read again on send instead of held while the message is written.
Attachment fileAttachment({required String name, required Uint8List bytes, Future<Uint8List> Function()? read}) =>
    Attachment(
      id: sha256.convert(bytes).toString(),
      ext: fileExt(name),
      kind: MediaKind.file,
      size: bytes.length,
      read: read ?? () async => bytes,
      file: FileInfo(name: name, bytes: bytes.length),
    );

final _hostExt = RegExp(r'^[a-z0-9]{1,16}$');

/// The extension the host keeps: lowercase `[a-z0-9]`, 1 to 16 characters,
/// else `bin`, so the upload name always matches what the host accepts; never
/// `part`, which the host keeps for uploads still arriving.
String fileExt(String name) {
  final dot = name.lastIndexOf('.');
  if (dot < 0) return 'bin';
  final ext = name.substring(dot + 1).toLowerCase();
  return ext != 'part' && _hostExt.hasMatch(ext) ? ext : 'bin';
}
