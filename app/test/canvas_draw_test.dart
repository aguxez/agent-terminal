import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/screens/box_attach.dart';
import 'package:agent_terminal/state/attach_files.dart';
import 'package:agent_terminal/state/media.dart';
import 'package:agent_terminal/state/preview_cache.dart';
import 'package:agent_terminal/state/sketch.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

const _ink = Color(0xff000000);
const _paper = Color(0xffffffff);

void main() {
  test('undo takes the last stroke off and clear takes them all', () {
    final sketch = Sketch()
      ..begin(const Offset(0.1, 0.1))
      ..extend(const Offset(0.2, 0.1))
      ..end()
      ..begin(const Offset(0.5, 0.5));
    expect(sketch.strokes, [
      [const Offset(0.1, 0.1), const Offset(0.2, 0.1)],
      [const Offset(0.5, 0.5)],
    ]);

    sketch.undo();
    expect(sketch.strokes, hasLength(1));
    sketch.extend(const Offset(0.9, 0.9));
    expect(sketch.strokes.single, hasLength(2), reason: 'a finger whose stroke was undone draws no more of another');

    sketch.clear();
    expect(sketch.isEmpty, isTrue);
    sketch.undo();
    expect(sketch.isEmpty, isTrue);
  });

  testWidgets('the PNG is the paper at a fixed size with the strokes in ink', (tester) async {
    await tester.runAsync(() async {
      final png = await drawingPng([
        [const Offset(0.25, 0.375), const Offset(0.75, 0.375)],
        [const Offset(0.5, 0.6)],
      ], pen: 0.02, ink: _ink, paper: _paper);
      final frame = await (await ui.instantiateImageCodec(png!)).getNextFrame();
      final pixels = (await frame.image.toByteData())!;
      int red(int x, int y) => pixels.getUint8((y * frame.image.width + x) * 4);

      expect((frame.image.width, frame.image.height), (drawingWidth, drawingHeight));
      expect(red(600, 450), 0, reason: 'the line, in units of the width');
      expect(red(600, 720), 0, reason: 'a tap is a dot');
      expect(red(600, 200), 255);
      frame.image.dispose();
    });
  });

  test('a pick keeps drawings and files, and replaces the photos it showed', () {
    Attachment photo(String id) => Attachment(id: id, ext: 'jpg', kind: MediaKind.photo, size: 1, read: () async => Uint8List(1));
    final drawing = drawingAttachment(Uint8List.fromList([1]), 1);
    final file = fileAttachment(name: 'a.pdf', bytes: Uint8List.fromList([2]));

    final held = [photo('old'), drawing, file];
    final picked = photo('new');

    expect(withMedia(held, [picked]), [picked, drawing, file]);
    expect((drawing.ext, drawing.kind, drawing.file, drawing.preview?.drawing), ('png', MediaKind.photo, null, 1));
  });

  test("a drawing's number outlasts a restart with its preview", () async {
    final folder = await Directory.systemTemp.createTemp('previews');
    addTearDown(() => folder.delete(recursive: true));
    final cache = DiskPreviewCache(() async => folder);
    final drawing = drawingAttachment(Uint8List.fromList([1, 2]), 2);

    await cache.write(drawing.id, drawing.preview!);

    expect((await cache.read(drawing.id))?.drawing, 2);
  });
}
