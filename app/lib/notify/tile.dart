/// The needs-you tile as the notification's large icon, drawn from the same
/// SVG logos and measures as Home's blocked `AgentTile`: yellow, a 1px ink
/// edge, the logo in ink and the ink corner bottom-left (DESIGN.md §6).
/// Android takes the large icon only as a bitmap, so the SVG is drawn into one
/// at post time instead of shipping raster copies.
library;

import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../design/style.dart';
import '../design/tokens.dart';

/// Pixels per side: Android scales the large icon down to its own size.
const tileBitmapSide = 192;

/// PNG bytes of [harness]'s needs-you tile, [side] pixels square; [sent]
/// draws it greyed, as the note reads once it is answered (AL frame 2).
Future<Uint8List> needsYouTile(String harness, {int side = tileBitmapSide, AssetBundle? bundle, bool sent = false}) async {
  final logo = await vg.loadPicture(SvgAssetLoader(AgentLogo.assetFor(harness), assetBundle: bundle), null);
  try {
    final recorder = ui.PictureRecorder();
    paintNeedsYouTile(ui.Canvas(recorder), side.toDouble(), logo, sent: sent);
    final image = await recorder.endRecording().toImage(side, side);
    try {
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      if (png == null) throw StateError('the tile did not encode');
      return png.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  } finally {
    logo.picture.dispose();
  }
}

/// Home's 50px blocked tile scaled to [side]; [sent] paints it greyed.
void paintNeedsYouTile(ui.Canvas canvas, double side, PictureInfo logo, {bool sent = false}) {
  final scale = side / AtSizes.tileSize;
  final (ground, ink, mark) = sent ? (AtColors.inkSoft, AtColors.inkSoft, AtColors.dim) : (AtColors.need, AtColors.needInk, AtColors.needInk);
  canvas.drawRect(ui.Rect.fromLTWH(0, 0, side, side), ui.Paint()..color = ground);

  // fitted inside the glyph box and centred, as SvgPicture's BoxFit.contain does
  final glyph = AtSizes.glyphSize * scale;
  final fit = glyph / (logo.size.width > logo.size.height ? logo.size.width : logo.size.height);
  canvas
    ..save()
    ..translate((side - logo.size.width * fit) / 2, (side - logo.size.height * fit) / 2)
    ..scale(fit)
    ..saveLayer(null, ui.Paint()..colorFilter = ui.ColorFilter.mode(mark, ui.BlendMode.srcIn))
    ..drawPicture(logo.picture)
    ..restore()
    ..restore();

  final edge = scale;
  canvas.drawRect(
    ui.Rect.fromLTWH(edge / 2, edge / 2, side - edge, side - edge),
    ui.Paint()
      ..color = ink
      ..style = ui.PaintingStyle.stroke
      ..strokeWidth = edge,
  );

  final corner = 12 * scale;
  canvas.drawPath(
    ui.Path()
      ..moveTo(0, side - corner)
      ..lineTo(0, side)
      ..lineTo(corner, side)
      ..close(),
    ui.Paint()..color = ink,
  );
}
