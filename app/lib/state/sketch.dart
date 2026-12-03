/// A drawing for a canvas note: finger strokes of one ink pen, and the photo
/// they become. No widgets here.
library;

import 'dart:ui';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../proto/messages.dart';
import 'media.dart';

/// The strokes drawn so far. Points are in units of the sheet's width, so a
/// sheet that changes size keeps the drawing.
final class Sketch extends ChangeNotifier {
  final List<List<Offset>> _strokes = [];
  List<Offset>? _open;

  List<List<Offset>> get strokes => _strokes;
  bool get isEmpty => _strokes.isEmpty;

  void begin(Offset at) {
    final stroke = [at];
    _open = stroke;
    _strokes.add(stroke);
    notifyListeners();
  }

  void extend(Offset to) {
    final stroke = _open;
    if (stroke == null) return;
    stroke.add(to);
    notifyListeners();
  }

  void end() => _open = null;

  void undo() {
    if (_strokes.isEmpty) return;
    _strokes.removeLast();
    _open = null;
    notifyListeners();
  }

  void clear() {
    if (_strokes.isEmpty) return;
    _strokes.clear();
    _open = null;
    notifyListeners();
  }
}

/// Draws [strokes] on a sheet [width] wide with a pen [pen] thick.
void paintStrokes(Canvas canvas, List<List<Offset>> strokes, {required double width, required double pen, required Color ink}) {
  final line = Paint()
    ..color = ink
    ..style = PaintingStyle.stroke
    ..strokeWidth = pen
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round;
  final dot = Paint()..color = ink;
  for (final stroke in strokes) {
    final first = stroke.first * width;
    if (stroke.length == 1) {
      canvas.drawCircle(first, pen / 2, dot);
      continue;
    }
    final path = Path()..moveTo(first.dx, first.dy);
    for (final point in stroke.skip(1)) {
      path.lineTo(point.dx * width, point.dy * width);
    }
    canvas.drawPath(path, line);
  }
}

const drawingWidth = 1200;
const drawingHeight = 900;

/// The PNG of [strokes] on [paper]. [pen] is the pen's thickness in units of
/// the sheet's width. Null when the phone could not encode it.
Future<Uint8List?> drawingPng(List<List<Offset>> strokes, {required double pen, required Color ink, required Color paper}) async {
  final recorder = PictureRecorder();
  final canvas = Canvas(recorder)..drawColor(paper, BlendMode.src);
  paintStrokes(canvas, strokes, width: drawingWidth.toDouble(), pen: pen * drawingWidth, ink: ink);
  final picture = recorder.endRecording();
  try {
    final image = await picture.toImage(drawingWidth, drawingHeight);
    try {
      final data = await image.toByteData(format: ImageByteFormat.png);
      return data?.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  } finally {
    picture.dispose();
  }
}

/// The photo a drawing goes up as, the [number]th on its note. The host keeps
/// no name for a photo: the name lives in the preview this phone holds.
Attachment drawingAttachment(Uint8List png, int number) => Attachment(
      id: sha256.convert(png).toString(),
      ext: 'png',
      kind: MediaKind.photo,
      size: png.length,
      read: () async => png,
      preview: MediaPreview(bytes: png, width: drawingWidth, height: drawingHeight, drawing: number),
    );
