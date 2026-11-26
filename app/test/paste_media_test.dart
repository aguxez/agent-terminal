import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/state/media.dart';
import 'package:agent_terminal/state/paste_media.dart';
import 'package:flutter_test/flutter_test.dart';

/// A 160x120 PNG.
final _png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAKAAAAB4CAIAAAD6wG44AAABBklEQVR42u3cwQmAMAxA0Q7iAKWjOISXOrygO+gG4klC8uAPEPpugbRd56HENU8AWIAFWIAFWIAFGLAAC7AAC7B+At7nViHAgAEDBgwYMGDAgAEDBgwYsE2WAAuwAAuwAAMWYAEWYAEWYAEGLMACLMACLMACLMCABViABViABViAAQtwme51iRlgwIABCzBgwIABAwYMGDBgwIAFGDBgwIABAwYMGDBgwEoMPEbXS2GBP84PGDBgwIABAwYMGDBgwIABAxZgwIAVIMCABViABViABViAAQuwAAuwAAuwANcFdn3kt1kBFmABFmABFmDAAizAAizAAizAgAVYgAVYgAVYgAU4fw85W6O83JW1qwAAAABJRU5ErkJggg==');

Future<MediaPreview?> _shaped(Uint8List bytes) async => MediaPreview(bytes: bytes, width: 320, height: 240);
Future<MediaPreview?> _unreadable(Uint8List _) async => null;

void main() {
  final bytes = Uint8List.fromList(List.filled(40, 7));

  test('a pasted photo is a photo with its own tile, under the type it came as', () async {
    final pick = await pastedAttachment('image/gif', bytes, preview: _shaped);
    final photo = pick.attached.single;
    expect(photo.kind, MediaKind.photo);
    expect(photo.ext, 'gif');
    expect(photo.file, isNull);
    expect(photo.preview?.width, 320);
    expect(photo.preview?.height, 240);
    expect(photo.id, hasLength(64));
    expect(await photo.read(), bytes);
    expect(pick.tooBig, isNull);
  });

  test('a pasted clip is a video, and a type the host keeps as neither is a file named for the paste', () async {
    final video = (await pastedAttachment('video/quicktime', bytes, preview: _shaped)).attached.single;
    expect(video.kind, MediaKind.video);
    expect(video.ext, 'mov');

    final pdf = (await pastedAttachment('application/pdf', bytes, preview: _shaped)).attached.single;
    expect(pdf.kind, MediaKind.file);
    expect(pdf.file?.name, 'pasted.pdf');
    expect(pdf.ext, 'pdf');

    final odd = (await pastedAttachment('image/x-icon', bytes, preview: _shaped)).attached.single;
    expect(odd.kind, MediaKind.file);
    expect(odd.ext, 'bin');
  });

  test('a photo the phone cannot read goes up as a file', () async {
    final pick = await pastedAttachment('image/png; charset=binary', bytes, preview: _unreadable);
    expect(pick.attached.single.kind, MediaKind.file);
    expect(pick.attached.single.file?.name, 'pasted.png');
  });

  test('a paste over 25 MB stays out, named as the note names it', () async {
    final big = Uint8List(fileMax + 1);
    final pick = await pastedAttachment('image/png', big, preview: _shaped);
    expect(pick.attached, isEmpty);
    expect(pick.tooBig?.name, 'pasted.png');
    expect(pick.tooBig?.size, fileMax + 1);
  });

  testWidgets('a photo larger than a preview is drawn down to one, and keeps its full size', (tester) async {
    await tester.runAsync(() async {
      final small = await photoPreview(_png);
      expect(small?.bytes, same(_png), reason: 'a small photo is its own tile');
      expect((small?.width, small?.height), (160, 120));

      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(const ui.Color(0xff336699), ui.BlendMode.src);
      final image = await recorder.endRecording().toImage(1440, 960);
      final big = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
      image.dispose();
      final drawn = await photoPreview(big);
      expect((drawn?.width, drawn?.height), (1440, 960));
      final codec = await ui.instantiateImageCodec(drawn!.bytes);
      final frame = await codec.getNextFrame();
      expect((frame.image.width, frame.image.height), (720, 480));
      frame.image.dispose();
      codec.dispose();
      expect(await photoPreview(Uint8List.fromList([1, 2, 3])), isNull);
    });
  });
}
