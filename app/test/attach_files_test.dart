import 'dart:convert';
import 'dart:typed_data';

import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/state/attach_files.dart';
import 'package:agent_terminal/state/media.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

PickedFile _picked(String name, int size, {Uint8List? bytes}) => PickedFile(
      name: name,
      size: size,
      read: () async => bytes ?? Uint8List(size),
    );

void main() {
  test('the extension is lowercase [a-z0-9] of 1 to 16 characters, else bin', () {
    expect(fileExt('crash-2026-11-17.LOG'), 'log');
    expect(fileExt('archive.tar.gz'), 'gz');
    expect(fileExt('Makefile'), 'bin', reason: 'no dot, no extension');
    expect(fileExt('notes.'), 'bin');
    expect(fileExt('weird.a-b'), 'bin');
    expect(fileExt('half.part'), 'bin', reason: 'the host keeps .part for uploads still arriving');
    expect(fileExt('x.${'a' * 16}'), 'a' * 16);
    expect(fileExt('x.${'a' * 17}'), 'bin');
  });

  test('sizes read in decimal, one decimal under 10 MB, as the design', () {
    expect(fileSize(512), '512 B');
    expect(fileSize(48000), '48 KB');
    expect(fileSize(1200000), '1.2 MB');
    expect(fileSize(61 * 1000000), '61 MB');
  });

  test('a file keeps its picked name and size, and its id is the SHA-256 of its bytes', () {
    final bytes = Uint8List.fromList(utf8.encode('boom\n'));
    final file = fileAttachment(name: 'crash.log', bytes: bytes);
    expect(file.kind, MediaKind.file);
    expect(file.id, sha256.convert(bytes).toString());
    expect(file.name, '${file.id}.log');
    expect(file.size, 5);
    expect(file.preview, isNull);
    expect(file.media.file?.name, 'crash.log');
    expect(file.media.file?.bytes, 5);
  });

  test('the first file over 25 MB stays out, the rest of the pick lands', () async {
    final pick = await attachFiles([
      _picked('small.txt', 10, bytes: Uint8List.fromList(List.filled(10, 1))),
      _picked('screen-recording-full.mp4', 61 * 1000000),
      _picked('second-big.zip', fileMax + 1),
      _picked('another.pdf', 20),
    ]);
    expect([for (final a in pick.attached) a.file?.name], ['small.txt', 'another.pdf']);
    expect(pick.tooBig?.name, 'screen-recording-full.mp4');
  });

  test('a file of exactly 25 MB fits', () async {
    final pick = await attachFiles([_picked('edge.bin', fileMax)]);
    expect(pick.attached, hasLength(1));
    expect(pick.tooBig, isNull);
  });
}
