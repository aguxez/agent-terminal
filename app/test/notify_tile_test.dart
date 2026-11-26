import 'dart:ui' as ui;
import 'dart:typed_data';

import 'package:agent_terminal/design/tokens.dart';
import 'package:agent_terminal/notify/tile.dart';
import 'package:flutter_test/flutter_test.dart';

/// The RGBA of one pixel of a decoded PNG.
Future<List<int>> _pixels(List<int> png, int side) async {
  final codec = await ui.instantiateImageCodec(Uint8List.fromList(png));
  final frame = await codec.getNextFrame();
  expect(frame.image.width, side);
  final data = await frame.image.toByteData(format: ui.ImageByteFormat.rawRgba);
  return data!.buffer.asUint8List();
}

List<int> _at(List<int> rgba, int side, int x, int y) {
  final i = (y * side + x) * 4;
  return rgba.sublist(i, i + 3);
}

List<int> _rgb(ui.Color c) => [(c.r * 255).round(), (c.g * 255).round(), (c.b * 255).round()];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final harness in ['claude', 'codex', 'hermes', 'opencode', 'pi', 'something-new']) {
    test('$harness: Home\'s blocked tile, drawn from its SVG', () async {
      const side = tileBitmapSide;
      final rgba = await _pixels(await needsYouTile(harness), side);
      final need = _rgb(AtColors.need);
      final ink = _rgb(AtColors.needInk);

      expect(_at(rgba, side, side ~/ 2, 10), need, reason: 'yellow fill');
      expect(_at(rgba, side, side ~/ 2, 1), ink, reason: 'the ink edge');
      expect(_at(rgba, side, 4, side - 4), ink, reason: 'the ink corner, bottom-left');
      expect(_at(rgba, side, side - 10, side - 10), need, reason: 'square everywhere else: no corner bottom-right');
      expect(_at(rgba, side, side - 1, 0), ink, reason: 'square corners: the edge reaches the very corner');

      var logo = 0;
      for (var y = side ~/ 4; y < side * 3 ~/ 4; y++) {
        for (var x = side ~/ 4; x < side * 3 ~/ 4; x++) {
          final p = _at(rgba, side, x, y);
          if (p[0] < 80 && p[1] < 80 && p[2] < 80) logo++;
        }
      }
      expect(logo, greaterThan(200), reason: 'the logo is drawn in ink in the middle');
    });
  }
}
