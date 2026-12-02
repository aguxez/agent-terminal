/// The canvas's camera: one translate and one scale over everything placed.
/// Pure math for what the gestures, the flights and the zoom handover do to it.
library;

import 'dart:math' as math;
import 'dart:ui';

import 'attention_memory.dart';

/// A world point is drawn at `point * scale + offset`.
final class Camera {
  const Camera({this.offset = Offset.zero, this.scale = 1});

  final Offset offset;
  final double scale;

  Offset toScreen(Offset world) => world * scale + offset;

  Offset toWorld(Offset screen) => (screen - offset) / scale;

  Rect rectToScreen(Rect world) => toScreen(world.topLeft) & (world.size * scale);

  Camera translated(Offset by) => Camera(offset: offset + by, scale: scale);

  /// The camera at [scale] that draws [world] at [screen].
  static Camera placing(Offset world, Offset screen, double scale) =>
      Camera(offset: screen - world * scale, scale: scale);

  static Camera lerp(Camera a, Camera b, double t) => Camera(
        offset: Offset.lerp(a.offset, b.offset, t)!,
        scale: a.scale + (b.scale - a.scale) * t,
      );

  @override
  bool operator ==(Object other) => other is Camera && other.offset == offset && other.scale == scale;

  @override
  int get hashCode => Object.hash(offset, scale);

  @override
  String toString() => 'Camera($offset, $scale)';
}

const minScale = 0.2;
const maxScale = 1.8;

/// The least `fit` zooms out to.
const minFitScale = 0.35;

/// Past a zoom limit the pinch meets resistance rather than a wall.
double rubberScale(double raw) {
  if (raw > maxScale) return maxScale * math.pow(raw / maxScale, 0.25).toDouble();
  if (raw < minScale) return minScale * math.pow(raw / minScale, 0.25).toDouble();
  return raw;
}

/// The camera after the fingers went from [fromFocal] to [focal] and spread by
/// [spread] since [from]: the world point under them stays under them.
Camera pinched(Camera from, {required Offset fromFocal, required Offset focal, double spread = 1}) {
  final scale = spread == 1 ? from.scale : rubberScale(from.scale * spread);
  return Camera.placing(from.toWorld(fromFocal), focal, scale);
}

/// Where [camera] settles when let go outside the limits, about [focal].
Camera clampScale(Camera camera, Offset focal) {
  final scale = camera.scale.clamp(minScale, maxScale);
  return scale == camera.scale ? camera : Camera.placing(camera.toWorld(focal), focal, scale);
}

/// The share of the viewport a pan keeps something placed in, per axis.
const _inSight = 1 / 3;

/// What a drag past that edge moves the canvas, per pixel of the finger.
const panGive = 0.35;

/// [camera] brought back until [content] still reaches [_inSight] of
/// [viewport] on each axis, or all of itself where it is smaller.
Camera keptInView(Camera camera, Rect content, Size viewport) {
  if (content.isEmpty || viewport.isEmpty) return camera;
  final on = camera.rectToScreen(content);
  double along(double start, double end, double room) {
    final keep = math.min(room * _inSight, end - start);
    if (end < keep) return keep - end;
    if (start > room - keep) return room - keep - start;
    return 0;
  }

  final by = Offset(along(on.left, on.right, viewport.width), along(on.top, on.bottom, viewport.height));
  return by == Offset.zero ? camera : camera.translated(by);
}

/// Where a drag to [raw] is drawn: past the edge it meets resistance.
Camera rubbered(Camera raw, Rect content, Size viewport) => _pastEdge(raw, content, viewport, panGive);

/// The drag that is drawn at [drawn], so a finger that catches the canvas past
/// an edge carries on from where it is.
Camera unrubbered(Camera drawn, Rect content, Size viewport) => _pastEdge(drawn, content, viewport, 1 / panGive);

Camera _pastEdge(Camera camera, Rect content, Size viewport, double gain) {
  final kept = keptInView(camera, content, viewport);
  return kept == camera ? camera : kept.translated((camera.offset - kept.offset) * gain);
}

const _margin = 16.0;

/// The whole of [bounds] in [viewport], never closer than [most] nor further
/// than [minFitScale]. An axis that still does not fit starts at its beginning.
Camera fitCamera(Rect bounds, Size viewport, {double most = 1}) {
  if (bounds.isEmpty || viewport.isEmpty) return const Camera(offset: Offset(_margin, _margin));
  final scale = math
      .min((viewport.width - 2 * _margin) / bounds.width, (viewport.height - 2 * _margin) / bounds.height)
      .clamp(minFitScale, most);
  double along(double room, double start, double size) =>
      size * scale <= room - 2 * _margin ? (room - size * scale) / 2 - start * scale : _margin - start * scale;
  return Camera(
    offset: Offset(
      along(viewport.width, bounds.left, bounds.width),
      along(viewport.height, bounds.top, bounds.height),
    ),
    scale: scale,
  );
}

/// A region read at full size: centred across, its head at the top.
Camera regionCamera(Rect region, Size viewport) => Camera.placing(
      region.topLeft,
      Offset(math.max(_margin, (viewport.width - region.width) / 2), _margin),
      1,
    );

/// [point] brought to where it can be read above the foot, [down] the surface
/// from its top, never zoomed out.
Camera pointCamera(Camera now, Offset point, Size viewport, {double down = 0.3}) => Camera.placing(
      point,
      Offset(viewport.width / 2, viewport.height * down),
      math.max(now.scale, 1.0).clamp(minScale, maxScale),
    );

/// Zoom is the zen control: between [_detail] and `_detail - _span` the inside
/// of a goal hands over to its summary, read off the scale itself.
const _detail = 0.85;
const _span = 0.25;

final class Handover {
  const Handover({this.far = 0, this.headScale = 1});

  factory Handover.at(double scale) {
    final far = ((_detail - scale) / _span).clamp(0.0, 1.0);
    return Handover(far: far, headScale: 1 + far * (math.min(1.9, 1 / scale) - 1));
  }

  /// 0 in detail, 1 as the summary alone.
  final double far;

  /// How far a head grows to stay readable.
  final double headScale;

  /// What is inside a region: gone by the halfway point, so the growing head
  /// never sits over half-faded rows.
  double get inside => math.max(0, 1 - 2 * far);

  /// Far enough that the summary is what is tapped.
  bool get isFar => far > 0.6;

  /// The head's scale in a region [height] tall whose head has [headRoom]: it
  /// never grows past its goal's box.
  double headScaleIn(double height, double headRoom) =>
      math.min(headScale, math.max(1, (height - 8) / headRoom));

  @override
  bool operator ==(Object other) => other is Handover && other.far == far && other.headScale == headScale;

  @override
  int get hashCode => Object.hash(far, headScale);
}

enum CanvasLens {
  all('all'),
  needsYou('needs you'),
  active('active'),
  loose('loose');

  const CanvasLens(this.word);

  final String word;
}

/// What a canvas remembers between visits, while the app runs.
final class CanvasMemory {
  Camera? camera;
  DateTime? leftAt;
  List<List<String>> columns = const [];

  /// Where loose notes were put by hand and where each thought sat down, in
  /// world pixels.
  final places = <String, Offset>{};

  /// What you put off, what moved that you have been to, and whether you
  /// were done.
  final attention = AttentionMemory();

  /// A short gap puts you back where you were; a long one opens on the whole
  /// workspace, so nothing finished or stalled out of sight.
  static const away = Duration(minutes: 10);

  Camera? resume(DateTime now) {
    final left = leftAt;
    return left == null || now.difference(left) >= away ? null : camera;
  }
}
