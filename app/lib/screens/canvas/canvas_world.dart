/// The canvas's world: its children stand at their own places and the camera is
/// one transform over all of them, so panning and zooming repaint and lay out
/// nothing.
library;

import 'dart:ui' show PointMode;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../../state/canvas_camera.dart';

class CanvasWorld extends MultiChildRenderObjectWidget {
  const CanvasWorld({required this.camera, required this.settle, required this.carry, required super.children, super.key});

  final ValueListenable<Camera> camera;

  /// 0 to 1 while things that changed place travel there.
  final Animation<double> settle;

  /// How far a finger has carried the lifted things, in world pixels.
  final ValueListenable<Offset> carry;

  @override
  RenderCanvasWorld createRenderObject(BuildContext context) => RenderCanvasWorld(camera, settle, carry);

  @override
  void updateRenderObject(BuildContext context, RenderCanvasWorld renderObject) => renderObject
    ..camera = camera
    ..settle = settle
    ..carry = carry;
}

/// A child's place in the world; [from] is where it is travelling from, and a
/// [lifted] one goes with the finger.
class CanvasItem extends ParentDataWidget<CanvasParentData> {
  const CanvasItem({required this.rect, required super.child, this.from, this.lifted = false, super.key});

  final Rect rect;
  final Offset? from;
  final bool lifted;

  @override
  void applyParentData(RenderObject renderObject) {
    final data = renderObject.parentData! as CanvasParentData;
    if (data.rect == rect && data.from == from && data.lifted == lifted) return;
    final resized = data.rect.size != rect.size;
    data
      ..rect = rect
      ..from = from
      ..lifted = lifted;
    final parent = renderObject.parent;
    if (parent is! RenderCanvasWorld) return;
    if (resized) parent.markNeedsLayout();
    parent
      ..markNeedsPaint()
      ..markNeedsSemanticsUpdate();
  }

  @override
  Type get debugTypicalAncestorWidgetClass => CanvasWorld;
}

class CanvasParentData extends ContainerBoxParentData<RenderBox> {
  Rect rect = Rect.zero;
  Offset? from;
  bool lifted = false;
}

class RenderCanvasWorld extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, CanvasParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, CanvasParentData> {
  RenderCanvasWorld(this._camera, this._settle, this._carry);

  ValueListenable<Offset> _carry;
  set carry(ValueListenable<Offset> value) {
    if (identical(value, _carry)) return;
    if (attached) {
      _carry.removeListener(_moved);
      value.addListener(_moved);
    }
    _carry = value;
    _moved();
  }

  ValueListenable<Camera> _camera;
  set camera(ValueListenable<Camera> value) {
    if (identical(value, _camera)) return;
    if (attached) {
      _camera.removeListener(_moved);
      value.addListener(_moved);
    }
    _camera = value;
    _moved();
  }

  Animation<double> _settle;
  set settle(Animation<double> value) {
    if (identical(value, _settle)) return;
    if (attached) {
      _settle.removeListener(_moved);
      value.addListener(_moved);
    }
    _settle = value;
    _moved();
  }

  void _moved() {
    markNeedsPaint();
    markNeedsSemanticsUpdate();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _camera.addListener(_moved);
    _settle.addListener(_moved);
    _carry.addListener(_moved);
  }

  @override
  void detach() {
    _camera.removeListener(_moved);
    _settle.removeListener(_moved);
    _carry.removeListener(_moved);
    super.detach();
  }

  @override
  void setupParentData(RenderObject child) {
    if (child.parentData is! CanvasParentData) child.parentData = CanvasParentData();
  }

  @override
  bool get sizedByParent => true;

  @override
  Size computeDryLayout(BoxConstraints constraints) => constraints.biggest;

  @override
  void performLayout() {
    var child = firstChild;
    while (child != null) {
      final data = child.parentData! as CanvasParentData;
      child.layout(BoxConstraints.tight(data.rect.size));
      child = data.nextSibling;
    }
  }

  Offset _at(CanvasParentData data) {
    final from = data.from;
    final rest = from == null ? data.rect.topLeft : Offset.lerp(from, data.rect.topLeft, _settle.value)!;
    return data.lifted ? rest + _carry.value : rest;
  }

  Matrix4 get _transform {
    final camera = _camera.value;
    return Matrix4.identity()
      ..translateByDouble(camera.offset.dx, camera.offset.dy, 0, 1)
      ..scaleByDouble(camera.scale, camera.scale, 1, 1);
  }

  void _paintAll(PaintingContext context, Offset offset) {
    var child = firstChild;
    while (child != null) {
      final data = child.parentData! as CanvasParentData;
      context.paintChild(child, offset + _at(data));
      child = data.nextSibling;
    }
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    layer = context.pushTransform(needsCompositing, offset, _transform, _paintAll, oldLayer: layer as TransformLayer?);
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    final at = _at(child.parentData! as CanvasParentData);
    transform
      ..multiply(_transform)
      ..translateByDouble(at.dx, at.dy, 0, 1);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) => result.addWithPaintTransform(
        transform: _transform,
        position: position,
        hitTest: (result, world) {
          var child = lastChild;
          while (child != null) {
            final data = child.parentData! as CanvasParentData;
            final target = child;
            final hit = result.addWithPaintOffset(
              offset: _at(data),
              position: world,
              hitTest: (result, local) => target.hitTest(result, position: local),
            );
            if (hit) return true;
            child = data.previousSibling;
          }
          return false;
        },
      );
}

/// The dots under everything, 24 apart in the world; further apart where they
/// would run together.
class CanvasGrid extends CustomPainter {
  CanvasGrid(this.camera, this.color) : super(repaint: camera);

  final ValueListenable<Camera> camera;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final now = camera.value;
    var step = 24 * now.scale;
    while (step < 12) {
      step *= 2;
    }
    final points = <Offset>[
      for (var x = now.offset.dx % step; x < size.width; x += step)
        for (var y = now.offset.dy % step; y < size.height; y += step) Offset(x, y),
    ];
    canvas.drawPoints(
      PointMode.points,
      points,
      Paint()
        ..color = color
        ..strokeCap = StrokeCap.round
        ..strokeWidth = (2.4 * now.scale).clamp(1.0, 3.0),
    );
  }

  @override
  bool shouldRepaint(CanvasGrid old) => old.camera != camera || old.color != color;
}
