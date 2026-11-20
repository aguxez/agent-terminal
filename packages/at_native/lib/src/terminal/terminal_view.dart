import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/services.dart';

import '../../at_native.dart';
import 'double_tap.dart';
import 'layout.dart';
import 'palette.dart';
import 'selection.dart';
import 'snapshot.dart';
import 'wheel.dart';
import 'wrapped.dart';

const String _family = 'GeistMono';
const String _package = 'at_native';
const double _lineHeightPerEm = 1.3;

/// The layout that fits [cols] across [width].
TerminalLayout _fitFor(double width, int cols) => layoutTerminal(
      availableWidth: math.max(width, 1),
      cols: math.max(cols, 1),
      advancePerEm: _advancePerEm(),
      lineHeightPerEm: _lineHeightPerEm,
    );

TerminalLayout _layoutAt(double fontSize) => layoutAtSize(
      fontSize: fontSize,
      advancePerEm: _advancePerEm(),
      lineHeightPerEm: _lineHeightPerEm,
    );

/// A double tap's zoom: the app's `--ease-out` over 240ms (decision BB).
const Duration _toggleTime = Duration(milliseconds: 240);
const Cubic _easeOut = Cubic(0.23, 1, 0.32, 1);

/// The raw view's text size, kept by the app per pane while it runs, and the
/// way the screen's pinch reaches the view: the screen's two-finger
/// recognizer owns the fingers, not the view.
class TerminalZoom {
  /// The size the view was left at; null opens it readable.
  double? fontSize;

  /// Left fitted to the width: it keeps fitting when the grid changes.
  bool fitted = false;

  _TerminalViewState? _view;

  void pinchStart() => _view?._pinchStart();

  /// [ratio] is the fingers' distance over their distance at [pinchStart];
  /// [focal] their midpoint, in global coordinates.
  void pinchUpdate(double ratio, Offset focal) => _view?._pinchUpdate(ratio, focal);

  void pinchEnd() => _view?._pinchEnd();
}

double? _advanceCache;

/// Advance width per em (a fraction of the font size), measured once.
double _advancePerEm() {
  final cached = _advanceCache;
  if (cached != null) return cached;
  final painter = TextPainter(
    text: TextSpan(
      text: 'M' * 100,
      style: const TextStyle(
        fontFamily: _family,
        package: _package,
        fontSize: 100,
        height: 1,
      ),
    ),
    textDirection: TextDirection.ltr,
    maxLines: 1,
  )..layout();
  final advance = painter.width / 100 / 100;
  painter.dispose();
  _advanceCache = advance;
  return advance;
}

/// The raw view: the grid in Geist Mono, its whole history reachable by a
/// one-finger drag the way a native terminal scrolls. It opens readable and
/// wraps long rows to the device width; [zoom] carries a pinch in and keeps
/// the size, and a double tap toggles fit ⇄ readable.
///
/// A program that takes the mouse wheel (a full-screen agent TUI) scrolls its
/// own history, so a drag there becomes wheel events for the pane instead.
///
/// Text is selected the way the zen view's is: a hold picks the word under the
/// finger and drags out from it, handles adjust either end, and the toolbar
/// copies. The selection stays local; nothing of it reaches the pane.
class TerminalView extends StatefulWidget {
  const TerminalView({
    super.key, required this.terminal, this.onSend, this.zoom, this.onResize,
  });

  final void Function(int cols, int rows)? onResize;

  final RawTerminal terminal;

  /// Kept by the app so the pane reopens at its size; without it the view
  /// keeps its own and opens readable each time.
  final TerminalZoom? zoom;

  /// Bytes for the pane. Only a mouse-tracking program's wheel events use it;
  /// without it such a drag sends nothing.
  final ValueChanged<Uint8List>? onSend;

  @override
  State<TerminalView> createState() => _TerminalViewState();
}

class _TerminalViewState extends State<TerminalView> with SingleTickerProviderStateMixin {
  final _scroll = ScrollController();
  final _hscroll = ScrollController();
  late final _scrolled = Listenable.merge([_scroll, _hscroll]);
  final _ownZoom = TerminalZoom();
  _WrappedTerminal? _wrapped;
  RawTerminal get _terminal => _wrapped ?? widget.terminal;

  void _wrap(TerminalLayout layout) {
    final original = widget.terminal;
    if (widget.onResize != null) {
      _wrapped = null;
      _cols = original.cols;
      _total = original.totalRows;
      return;
    }
    if (original is! SnapshotSource) return;
    final columns = math.max(2, (_box.width / layout.cellWidth).floor());
    if (_wrapped == null || !identical(_wrapped!.original, original)) {
      _wrapped = _WrappedTerminal(original, original as SnapshotSource, columns);
    } else {
      _wrapped!.update(columns);
    }
    _cols = _terminal.cols;
    _total = _terminal.totalRows;
  }
  late final _toggle = AnimationController(vsync: this, duration: _toggleTime);

  TerminalZoom get _zoom => widget.zoom ?? _ownZoom;

  /// The box and the layout the last build drew, for the gestures that follow it.
  Size _box = Size.zero;
  TerminalLayout _laid = const TerminalLayout(fontSize: 12, cellWidth: 7, cellHeight: 15);

  /// Where a zoom holds still: a point in the content, in ems, and the spot in
  /// the view it stays under.
  Offset _anchorEm = Offset.zero;
  GridPoint? _anchorCell;
  double _anchorRowFraction = 0;
  Offset _anchorAt = Offset.zero;
  double _toggleFrom = 0;
  double _toggleTo = 0;
  double _pinchFrom = 0;
  bool _pinchAnchored = false;

  /// A pinch or a double tap is running; text is re-laid out once it ends.
  bool _zooming = false;
  final _taps = DoubleTapWatch();
  final _wheel = WheelDrag();
  final _runs = _RunCache();

  late int _cols = _terminal.cols;
  late int _total = _terminal.totalRows;
  late bool _mouse = _terminal.mouseTracking;

  bool get _pinLiveScreen => widget.onResize != null && _mouse;

  /// The view follows new output while it sits at the bottom (decision J).
  /// Scrolled up it stays put: the offset is measured from the top of the
  /// content, so lines arriving below never move the rows on screen.
  bool _follow = true;

  GridSelection? _selection;

  /// The word a hold picked: dragging from it keeps the whole word.
  GridSelection? _pressed;

  /// The end that stays put while a handle is dragged, and where the dragged
  /// end's finger point is in the content.
  GridPoint? _fixed;
  Offset _dragPoint = Offset.zero;
  bool _dragging = false;

  final _menu = ContextMenuController();
  final _portal = OverlayPortalController();

  @override
  void initState() {
    super.initState();
    _portal.show();
    widget.terminal.addListener(_onTerminal);
    _zoom._view = this;
    _toggle.addListener(_toggleTick);
    WidgetsBinding.instance.addPostFrameCallback((_) => _open());
  }

  @override
  void didUpdateWidget(TerminalView old) {
    super.didUpdateWidget(old);
    final oldZoom = old.zoom ?? _ownZoom;
    if (!identical(oldZoom, _zoom)) {
      if (identical(oldZoom._view, this)) oldZoom._view = null;
      _zoom._view = this;
    }
    if (identical(old.terminal, widget.terminal)) return;
    old.terminal.removeListener(_onTerminal);
    widget.terminal.addListener(_onTerminal);
    _runs.clear();
    _clearSelection();
    _wrapped = null;
    _follow = true;
    _cols = _terminal.cols;
    _total = _terminal.totalRows;
    _mouse = _terminal.mouseTracking;
    WidgetsBinding.instance.addPostFrameCallback((_) => _open());
  }

  @override
  void dispose() {
    widget.terminal.removeListener(_onTerminal);
    if (identical(_zoom._view, this)) _zoom._view = null;
    _toggle.dispose();
    _menu.remove();
    _runs.dispose();
    _scroll.dispose();
    _hscroll.dispose();
    super.dispose();
  }

  /// At the bottom, with the cursor's column in view: where typing shows.
  void _open() {
    _toBottom();
    final ref = _terminal;
    if (!mounted || !_hscroll.hasClients || ref is! SnapshotSource) return;
    final source = ref as SnapshotSource;
    final snapshot = source.captureWindow(
      firstRow: math.max(0, ref.totalRows - ref.rows),
      rows: ref.rows,
    );
    final col = snapshot.cursorCol;
    if (col == null) return;
    final position = _hscroll.position;
    // The cursor sits two thirds across, so what was typed before it shows too.
    position.jumpTo(
      (col * _laid.cellWidth - _box.width * 0.66).clamp(0.0, position.maxScrollExtent),
    );
  }

  double get _hoff => _hscroll.hasClients ? _hscroll.position.pixels : 0;

  double get _fit => _fitFor(_box.width, widget.terminal.cols).fontSize;

  /// The size this build draws at: the zoom it was left at within the range
  /// this grid allows, or readable on first open.
  double _fontSize(double fit) {
    final zoom = _zoom;
    final size = zoom.fontSize;
    if (widget.onResize != null) {
      return (size ?? readableFontSize).clamp(8.0, maxZoomFontSize);
    }
    if (zoom.fitted || size == null) return zoom.fitted ? fit : openingFontSize(fit);
    return clampZoom(size, fit);
  }

  void _anchor(Offset at) {
    _anchorAt = at;
    _anchorEm = Offset(_hoff + at.dx, _offset + at.dy) / _laid.fontSize;
    final display = _cellAt(at, _laid);
    _anchorCell = _wrapped?.grid.sourcePoint(display);
    _anchorRowFraction = ((_offset + at.dy) / _laid.cellHeight) % 1;
  }

  /// Draws at [fontSize] with the anchored content still under its spot. The
  /// offsets are set before the layout that uses them, so no frame shows the
  /// new size at the old place.
  void _zoomTo(double fontSize) {
    final fit = _fit;
    final size = widget.onResize == null
        ? clampZoom(fontSize, fit)
        : fontSize.clamp(8.0, maxZoomFontSize);
    _zoom
      ..fontSize = size
      ..fitted = widget.onResize == null && (size - fit).abs() < 0.01;
    final next = _layoutAt(size);
    final oldCols = _cols;
    _wrap(next);
    if (_cols != oldCols) {
      _runs.clear();
      _dropSelection();
    }
    final wide = math.max(_box.width, next.cellWidth * _cols);
    final tall = math.max(_box.height, next.cellHeight * math.max(_total, 1));
    final x = (_anchorEm.dx * size - _anchorAt.dx).clamp(0.0, wide - _box.width);
    final anchorCell = _anchorCell;
    final row = anchorCell == null ? null : _wrapped?.grid.displayPoint(anchorCell).row;
    final anchorY = row == null ? _anchorEm.dy * size : (row + _anchorRowFraction) * next.cellHeight;
    final y = _pinLiveScreen
        ? tall - _box.height
        : (anchorY - _anchorAt.dy).clamp(0.0, tall - _box.height);
    if (size == _laid.fontSize) {
      // Held at an end of the range, the fingers only pan: the extents are
      // current, and a jump tells the viewports to move.
      if (_hscroll.hasClients) _hscroll.jumpTo(x);
      if (_scroll.hasClients) _scroll.jumpTo(y);
      return;
    }
    if (_hscroll.hasClients) _hscroll.position.correctPixels(x);
    if (_scroll.hasClients) _scroll.position.correctPixels(y);
    setState(() {});
  }

  /// After a zoom the view follows output again only from the bottom.
  void _followIfAtEnd() {
    if (_scroll.hasClients) _follow = _scroll.position.extentAfter <= 1;
  }

  void _pinchStart() {
    _toggle.stop();
    _menu.remove();
    _follow = false;
    _zooming = true;
    _pinchFrom = _laid.fontSize;
    _pinchAnchored = false;
  }

  void _pinchUpdate(double ratio, Offset focal) {
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return;
    final at = box.globalToLocal(focal);
    // The content under the fingers when they started stays under their
    // midpoint, so moving them pans while they zoom.
    if (!_pinchAnchored) {
      _pinchAnchored = true;
      _anchor(at);
    }
    _anchorAt = at;
    _zoomTo(_pinchFrom * ratio);
  }

  void _pinchEnd() {
    _followIfAtEnd();
    setState(() => _zooming = false);
    if (_selection != null) _showMenu();
  }

  void _onPointer(PointerEvent event) {
    final at = _taps.handle(event);
    if (at != null) _doubleTap(at);
  }

  void _doubleTap(Offset at) {
    final to = widget.onResize == null
        ? toggledFontSize(_laid.fontSize, _fit)
        : readableFontSize;
    if (to == null) return;
    _menu.remove();
    _anchor(at);
    if (MediaQuery.disableAnimationsOf(context)) {
      _zoomTo(to);
      _settleZoom();
      return;
    }
    _toggleFrom = _laid.fontSize;
    _toggleTo = to;
    _zooming = true;
    _toggle.forward(from: 0).whenComplete(_settleZoom);
  }

  void _toggleTick() {
    final t = _easeOut.transform(_toggle.value);
    _zoomTo(_toggleFrom + (_toggleTo - _toggleFrom) * t);
  }

  void _settleZoom() {
    if (!mounted) return;
    _followIfAtEnd();
    setState(() => _zooming = false);
  }

  // Output chunks can arrive several times per frame. Reproject in build so
  // a burst reads the native history once rather than once per chunk.
  void _onTerminal() {
    _wrapped?.invalidate();
    setState(() => _mouse = widget.terminal.mouseTracking);
    if (_follow || _pinLiveScreen) _scheduleBottom();
  }

  void _scheduleBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) => _toBottom());
  }

  void _toBottom() {
    if (!mounted || !_scroll.hasClients) return;
    final position = _scroll.position;
    if (position.pixels != position.maxScrollExtent) {
      position.jumpTo(position.maxScrollExtent);
    }
  }

  bool _onUserScroll(UserScrollNotification notification) {
    if (notification.depth != 0) return false;
    if (notification.direction == ScrollDirection.idle) {
      _follow = notification.metrics.extentAfter <= 1;
      if (_selection != null && !_dragging) _showMenu();
    } else {
      _follow = false;
      _menu.remove();
    }
    return false;
  }


  void _dropSelection() {
    _selection = null;
    _pressed = null;
    _fixed = null;
    _dragging = false;
    _menu.remove();
  }

  void _clearSelection() {
    if (_selection == null && !_menu.isShown) return;
    if (mounted) {
      setState(_dropSelection);
    } else {
      _dropSelection();
    }
  }

  void _select(GridSelection selection) {
    setState(() => _selection = selection);
  }

  double get _offset => _scroll.hasClients ? _scroll.position.pixels : 0;

  /// The cell under [local], a point in the view's box.
  GridPoint _cellAt(Offset local, TerminalLayout layout) {
    final row = ((local.dy + _offset) / layout.cellHeight).floor();
    final col = ((local.dx + _hoff) / layout.cellWidth).floor();
    return GridPoint(
      row.clamp(0, math.max(_terminal.totalRows - 1, 0)),
      col.clamp(0, math.max(_terminal.cols - 1, 0)),
    );
  }

  /// Cells of rows [first, first + count), by absolute row.
  Map<int, List<String?>> _cells(int first, int count) {
    final ref = _terminal;
    if (ref is! SnapshotSource) return const <int, List<String?>>{};
    final source = ref as SnapshotSource;
    final snapshot = source.captureWindow(firstRow: first, rows: count);
    return <int, List<String?>>{
      for (var i = 0; i < snapshot.rowsData.length; i++)
        snapshot.topRow + i: rowCells(snapshot.rowsData[i], ref.cols),
    };
  }

  void _holdStart(LongPressStartDetails details, TerminalLayout layout) {
    if (_terminal is! SnapshotSource || Overlay.maybeOf(context) == null) {
      return;
    }
    final at = _cellAt(details.localPosition, layout);
    final row = _cells(at.row, 1)[at.row] ?? const <String?>[];
    final word = wordAt(row, at.row, at.col);
    _menu.remove();
    _pressed = word;
    _select(word);
    HapticFeedback.selectionClick();
  }

  void _holdMove(LongPressMoveUpdateDetails details, TerminalLayout layout) {
    final word = _pressed;
    if (word == null) return;
    final at = _cellAt(details.localPosition, layout);
    final next = at.compareTo(word.start) < 0
        ? GridSelection(at, word.end)
        : GridSelection(word.start, at.compareTo(word.end) > 0 ? at : word.end);
    if (next != _selection) _select(next);
  }

  void _holdEnd() {
    // The handles show once the finger is up.
    setState(() => _pressed = null);
    if (_selection != null) _showMenu();
  }

  /// Where a handle sits: the bottom of its row, on the selection's edge.
  Offset _handlePoint(GridPoint at, TerminalLayout layout, {required bool start}) =>
      Offset(
        (start ? at.col : at.col + 1) * layout.cellWidth,
        (at.row + 1) * layout.cellHeight,
      );

  void _handleStart(bool start, TerminalLayout layout) {
    final selection = _selection;
    if (selection == null) return;
    _fixed = start ? selection.end : selection.start;
    // The middle of the dragged end's row, so the finger's travel picks rows
    // the way the handle reads.
    _dragPoint = _handlePoint(start ? selection.start : selection.end, layout, start: start) -
        Offset(0, layout.cellHeight / 2);
    _dragging = true;
    _menu.remove();
  }

  void _handleMove(DragUpdateDetails details, bool start, TerminalLayout layout) {
    final fixed = _fixed;
    if (fixed == null) return;
    _dragPoint += details.delta;
    final row = (_dragPoint.dy / layout.cellHeight).floor();
    final edge = (_dragPoint.dx / layout.cellWidth).round();
    final col = start ? edge : edge - 1;
    final at = GridPoint(
      row.clamp(0, math.max(_terminal.totalRows - 1, 0)),
      col.clamp(0, math.max(_terminal.cols - 1, 0)),
    );
    final next = GridSelection(fixed, at);
    if (next != _selection) _select(next);
  }

  void _handleEnd() {
    _fixed = null;
    _dragging = false;
    if (_selection != null) _showMenu();
  }

  void _showMenu() {
    final selection = _selection;
    final box = context.findRenderObject();
    if (selection == null || box is! RenderBox || !box.hasSize) return;
    final layout = _laid;
    final top = selection.start.row * layout.cellHeight - _offset;
    final bottom = (selection.end.row + 1) * layout.cellHeight - _offset;
    final x = selection.start.row == selection.end.row
        ? ((selection.start.col + selection.end.col + 1) / 2 * layout.cellWidth - _hoff)
            .clamp(0.0, box.size.width)
        : box.size.width / 2;
    final anchors = TextSelectionToolbarAnchors(
      primaryAnchor: box.localToGlobal(Offset(x, math.max(top, 0))),
      secondaryAnchor: box.localToGlobal(
        Offset(x, math.min(bottom, box.size.height)),
      ),
    );
    _menu.show(
      context: context,
      contextMenuBuilder: (context) => AdaptiveTextSelectionToolbar.buttonItems(
        anchors: anchors,
        buttonItems: <ContextMenuButtonItem>[
          ContextMenuButtonItem(type: ContextMenuButtonType.copy, onPressed: _copy),
          ContextMenuButtonItem(
            type: ContextMenuButtonType.selectAll,
            onPressed: _selectAll,
          ),
        ],
      ),
    );
  }

  void _copy() {
    final selection = _selection;
    if (selection == null) return;
    final count = selection.end.row - selection.start.row + 1;
    final rows = _cells(selection.start.row, count);
    final text = _wrapped?.grid.copy(selection) ?? selectedText(
      selection,
      _terminal.cols,
      (row) => rows[row] ?? const <String?>[],
    );
    unawaited(Clipboard.setData(ClipboardData(text: text)));
    _clearSelection();
  }

  void _selectAll() {
    final total = _terminal.totalRows;
    if (total <= 0) return;
    _menu.remove();
    _select(GridSelection(
      const GridPoint(0, 0),
      GridPoint(total - 1, math.max(_terminal.cols - 1, 0)),
    ));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _showMenu();
    });
  }

  List<Widget> _handles(
    BuildContext overlayContext,
    TerminalLayout layout,
    double height,
  ) {
    final selection = _selection;
    final box = context.findRenderObject();
    final overlay = Overlay.maybeOf(overlayContext)?.context.findRenderObject();
    if (selection == null ||
        _pressed != null ||
        box is! RenderBox ||
        !box.hasSize ||
        overlay is! RenderBox) {
      return const <Widget>[];
    }
    final controls = materialTextSelectionHandleControls;
    final size = controls.getHandleSize(layout.cellHeight);
    const pad = 12.0;
    Widget? handle(bool start) {
      final at = start ? selection.start : selection.end;
      final point = _handlePoint(at, layout, start: start) - Offset(_hoff, _offset);
      // A handle whose cell is scrolled out of the view is not drawn.
      if (point.dy < layout.cellHeight / 2 ||
          point.dy > height + layout.cellHeight / 2 ||
          point.dx < -layout.cellWidth ||
          point.dx > _box.width + layout.cellWidth) {
        return null;
      }
      final type = start ? TextSelectionHandleType.left : TextSelectionHandleType.right;
      final anchor = controls.getHandleAnchor(type, layout.cellHeight);
      final spot = overlay.globalToLocal(box.localToGlobal(point));
      return Positioned(
        left: spot.dx - anchor.dx - pad,
        top: spot.dy - anchor.dy - pad,
        child: GestureDetector(
          key: ValueKey<String>(start ? 'raw-selection-start' : 'raw-selection-end'),
          behavior: HitTestBehavior.opaque,
          dragStartBehavior: DragStartBehavior.down,
          onPanStart: (_) => _handleStart(start, layout),
          onPanUpdate: (details) => _handleMove(details, start, layout),
          onPanEnd: (_) => _handleEnd(),
          onPanCancel: _handleEnd,
          child: Padding(
            padding: const EdgeInsets.all(pad),
            child: SizedBox.fromSize(
              size: size,
              child: controls.buildHandle(context, type, layout.cellHeight),
            ),
          ),
        ),
      );
    }

    return <Widget>[?handle(true), ?handle(false)];
  }

  /// One notch per row of finger travel, at the cell under the finger.
  void _wheelDrag(DragUpdateDetails details, TerminalLayout layout) {
    final send = widget.onSend;
    var travel = details.delta.dy;
    if (!_pinLiveScreen && _scroll.hasClients) {
      final position = _scroll.position;
      final next = (position.pixels - travel).clamp(0.0, position.maxScrollExtent);
      final consumed = position.pixels - next;
      if (consumed != 0) {
        position.jumpTo(next);
        travel -= consumed;
        _followIfAtEnd();
      }
    }
    final notches = _wheel.travel(travel, layout.cellHeight);
    if (send == null || notches.isEmpty) return;
    final cols = math.max(widget.terminal.cols, 1);
    final rows = math.max(widget.terminal.rows, 1);
    final top = _scroll.hasClients ? _scroll.position.pixels ~/ layout.cellHeight : 0;
    final col = (details.localPosition.dx + _hoff) ~/ layout.cellWidth;
    // Mouse reports address the live screen, below any scrollback.
    final displayRow = top + details.localPosition.dy ~/ layout.cellHeight;
    final point = _wrapped?.grid.sourcePoint(GridPoint(displayRow, col)) ??
        GridPoint(displayRow, col);
    final row = point.row - widget.terminal.scrollbackRows;
    final bytes = BytesBuilder(copy: false);
    for (final notch in notches) {
      bytes.add(
        sgrWheel(up: notch > 0, col: point.col, row: row, cols: cols, rows: rows),
      );
    }
    send(bytes.takeBytes());
  }

  (int, int)? _requestedGrid;
  bool _resizeScheduled = false;

  void _scheduleResize() {
    if (_resizeScheduled || _zooming || widget.onResize == null) return;
    _resizeScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _resizeScheduled = false;
      if (!mounted || _zooming || _box.isEmpty) return;
      final grid = (
        (_box.width / _laid.cellWidth).floor().clamp(8, 512),
        (_box.height / _laid.cellHeight).floor().clamp(4, 256),
      );
      if (grid == _requestedGrid) return;
      _requestedGrid = grid;
      widget.onResize?.call(grid.$1, grid.$2);
    });
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final selectionColor = DefaultSelectionStyle.of(context).selectionColor ??
            const Color(0x6633B5E5);
        final width = constraints.maxWidth;
        final height = constraints.maxHeight;
        final box = Size(width, height);
        if (_pinLiveScreen && box != _box) _scheduleBottom();
        _box = box;
        final layout = _layoutAt(_fontSize(_fitFor(width, widget.terminal.cols).fontSize));
        final previousCols = _cols;
        final previousTotal = _total;
        _wrap(layout);
        if (_cols != previousCols) {
          _dropSelection();
          _runs.clear();
          if (_follow) _scheduleBottom();
        }
        if (_total < previousTotal) {
          _dropSelection();
          WidgetsBinding.instance.addPostFrameCallback((_) => _followIfAtEnd());
        }
        _laid = layout;
        _scheduleResize();
        final content = layout.cellHeight * math.max(_total, 1);
        final wide = math.max(width, layout.cellWidth * math.max(_cols, 1));
        final scroll = SingleChildScrollView(
          controller: _scroll,
          // A terminal's history has ends; it does not spring back.
          physics: _mouse
              ? const NeverScrollableScrollPhysics()
              : const ClampingScrollPhysics(),
          child: SizedBox(
            width: wide,
            height: math.max(content, height),
            child: CustomPaint(
              painter: _TerminalPainter(
                terminal: _terminal,
                scroll: _scroll,
                runs: _runs,
                layout: layout,
                settled: !_zooming,
                viewport: height,
                selection: _selection,
                selectionColor: selectionColor,
              ),
            ),
          ),
        );
        final rows = NotificationListener<UserScrollNotification>(
          onNotification: _onUserScroll,
          child: scroll,
        );
        // Both viewports keep the gesture tree stable while text reflows.
        final list = widget.onResize == null
            ? SingleChildScrollView(
                controller: _hscroll,
                scrollDirection: Axis.horizontal,
                physics: const ClampingScrollPhysics(),
                child: SizedBox(width: wide, height: height, child: rows),
              )
            : ClipRect(child: rows);
        final selecting = _selection != null;
        final view = GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: selecting ? _clearSelection : null,
          onLongPressStart: (details) => _holdStart(details, layout),
          onLongPressMoveUpdate: (details) => _holdMove(details, layout),
          onLongPressEnd: (_) => _holdEnd(),
          onLongPressCancel: _holdEnd,
          onVerticalDragStart: _mouse
              ? (_) {
                  _wheel.reset();
                  _menu.remove();
                }
              : null,
          onVerticalDragUpdate: _mouse ? (details) => _wheelDrag(details, layout) : null,
          onVerticalDragEnd: _mouse && selecting ? (_) => _showMenu() : null,
          onVerticalDragCancel: _mouse ? _wheel.reset : null,
          child: Listener(
            onPointerDown: _onPointer,
            onPointerUp: _onPointer,
            onPointerCancel: _onPointer,
            child: list,
          ),
        );
        // Handles hang below their row, past the view's bottom edge when the
        // selection ends on the last row, so they live in the overlay where
        // the whole handle takes touches. Without an overlay there is nothing
        // to draw a toolbar in either, so the view only scrolls.
        if (Overlay.maybeOf(context) == null) return view;
        return OverlayPortal(
          controller: _portal,
          overlayChildBuilder: (context) => ListenableBuilder(
            listenable: _scrolled,
            builder: (context, _) => Stack(
              clipBehavior: Clip.none,
              children: _handles(context, layout, height),
            ),
          ),
          child: view,
        );
      },
    );
  }
}

/// One styled run of a row, placed at its first column.
final class _RunPaint {
  const _RunPaint({required this.x, required this.span, required this.text});

  final double x;

  /// The width its cells take; the glyphs are squeezed or stretched to it.
  final double span;
  final TextPainter text;
}

/// A row laid out once and reused while it stays on screen.
final class _LaidRow {
  _LaidRow(List<CellRun> cells, TerminalLayout layout)
      : text = _layoutRuns(cells, layout);

  final List<_RunPaint> text;

  void dispose() {
    for (final run in text) {
      run.text.dispose();
    }
  }
}

List<_RunPaint> _layoutRuns(List<CellRun> runs, TerminalLayout layout) =>
    <_RunPaint>[
      for (final run in runs)
        if (!run.isBlank)
          _RunPaint(
            x: run.startCol * layout.cellWidth,
            span: (run.endCol - run.startCol) * layout.cellWidth,
            text: TextPainter(
              text: TextSpan(
                text: run.text,
                style: TextStyle(
                  fontFamily: _family,
                  package: _package,
                  fontSize: layout.fontSize,
                  height: 1,
                  color: Color(run.style.fg.toARGB32()),
                  fontWeight:
                      run.style.bold ? FontWeight.w700 : FontWeight.w400,
                  fontStyle:
                      run.style.italic ? FontStyle.italic : FontStyle.normal,
                ),
              ),
              textDirection: TextDirection.ltr,
              maxLines: 1,
            )..layout(),
          ),
    ];

/// The laid-out rows the painter keeps between frames.
///
/// Rows are keyed by their absolute number so a fling reuses the rows still on
/// screen; a write makes every row stale at once, and the oldest go first.
final class _RunCache {
  static const int _capacity = 400;

  final LinkedHashMap<int, _LaidRow> _rows = LinkedHashMap<int, _LaidRow>();
  TerminalLayout? _layout;
  int _version = -1;

  /// The size rows are laid out at. While a zoom runs it stays where the zoom
  /// started and the painter scales it: laying every row out again on each
  /// move of the fingers would cost the frame. Settled, rows laid out at
  /// another size are dropped.
  TerminalLayout use(TerminalLayout layout, {required bool settled}) {
    final current = _layout;
    if (current != null && (!settled || current.fontSize == layout.fontSize)) return current;
    _layout = layout;
    clear();
    return layout;
  }

  void absorb(TerminalSnapshot snapshot, TerminalLayout layout) {
    if (snapshot.version != _version) {
      _version = snapshot.version;
      clear();
    }
    for (var i = 0; i < snapshot.rowsData.length; i++) {
      final absolute = snapshot.topRow + i;
      final cells = snapshot.rowsData[i];
      // Within one version a row's content is fixed, whichever window read it,
      // so a fling lays out only the rows it brings into view.
      _rows[absolute] = _rows.remove(absolute) ?? _LaidRow(cells, layout);
    }
    while (_rows.length > _capacity) {
      _rows.remove(_rows.keys.first)?.dispose();
    }
  }

  _LaidRow? operator [](int row) => _rows[row];

  void clear() {
    for (final row in _rows.values) {
      row.dispose();
    }
    _rows.clear();
  }

  void dispose() {
    clear();
    _version = -1;
  }
}

class _TerminalPainter extends CustomPainter {
  _TerminalPainter({
    required this.terminal,
    required this.scroll,
    required this.runs,
    required this.layout,
    required this.settled,
    required this.viewport,
    required this.selection,
    required this.selectionColor,
  }) : super(repaint: Listenable.merge(<Listenable>[terminal, scroll]));

  final RawTerminal terminal;
  final ScrollController scroll;
  final _RunCache runs;
  final TerminalLayout layout;

  /// No zoom is running: text is laid out at [layout]'s own size.
  final bool settled;

  /// Height of the box the view scrolls inside, in pixels.
  final double viewport;

  final GridSelection? selection;
  final Color selectionColor;

  @override
  void paint(Canvas canvas, Size size) {
    final ref = terminal;
    if (ref is! SnapshotSource) {
      canvas.drawRect(
        Offset.zero & size,
        Paint()..color = const Color(terminalBackground),
      );
      return;
    }
    // RawTerminal and SnapshotSource are unrelated interfaces, so the check
    // above cannot promote; the cast is what the check just proved.
    final source = ref as SnapshotSource;
    final textLayout = runs.use(layout, settled: settled);
    // Text laid out at another size during a zoom is drawn scaled to this one.
    final k = layout.fontSize / textLayout.fontSize;
    final cellHeight = layout.cellHeight;
    final offset = scroll.hasClients ? scroll.position.pixels : 0.0;
    final firstRow = offset <= 0 ? 0 : (offset / cellHeight).floor();
    final visible = (viewport / cellHeight).ceil() + 2;
    final snapshot = source.captureWindow(firstRow: firstRow, rows: visible);
    runs.absorb(snapshot, textLayout);

    final background = snapshot.background;
    // Only the band the user can see is filled: the content behind it may be
    // thousands of rows long.
    canvas.drawRect(
      Rect.fromLTWH(
        0,
        math.max(0, offset - cellHeight),
        size.width,
        viewport + 3 * cellHeight,
      ),
      Paint()..color = background,
    );

    final fill = Paint();
    final textTop = (cellHeight - layout.fontSize) / 2;
    final bandEnd = offset + viewport;
    for (var i = 0; i < snapshot.rowsData.length; i++) {
      final absolute = snapshot.topRow + i;
      final y = absolute * cellHeight;
      if (y >= bandEnd) break;
      if (y + cellHeight <= offset) continue;
      for (final run in snapshot.rowsData[i]) {
        final bg = Color(run.style.bg.toARGB32());
        if (bg != background) {
          fill.color = bg;
          canvas.drawRect(
            Rect.fromLTWH(
              run.startCol * layout.cellWidth,
              y,
              (run.endCol - run.startCol) * layout.cellWidth,
              cellHeight,
            ),
            fill,
          );
        }
      }
      final picked = selection?.colsOn(absolute, ref.cols);
      if (picked != null) {
        fill.color = selectionColor;
        canvas.drawRect(
          Rect.fromLTWH(
            picked.$1 * layout.cellWidth,
            y,
            (picked.$2 - picked.$1 + 1) * layout.cellWidth,
            cellHeight,
          ),
          fill,
        );
      }
      final laid = runs[absolute];
      if (laid == null) continue;
      for (final run in laid.text) {
        final drawn = run.text.width;
        // Glyphs Geist Mono lacks (❯, ⚠, braille) come from a fallback font
        // with another advance; pin the run to its cells so columns line up.
        final pinned = drawn <= 0 || (drawn - run.span).abs() < 0.5;
        if (pinned && k == 1) {
          run.text.paint(canvas, Offset(run.x, y + textTop));
          continue;
        }
        canvas
          ..save()
          ..translate(run.x * k, y + textTop)
          ..scale(k * (pinned ? 1 : run.span / drawn), k);
        run.text.paint(canvas, Offset.zero);
        canvas.restore();
      }
    }

    final cursorRow = snapshot.cursorRow;
    final cursorCol = snapshot.cursorCol;
    if (snapshot.cursorVisible &&
        cursorCol != null &&
        cursorRow != null &&
        cursorRow >= snapshot.topRow &&
        cursorRow < snapshot.topRow + snapshot.rowsData.length &&
        cursorRow * cellHeight < bandEnd) {
      final rect = Rect.fromLTWH(
        cursorCol * layout.cellWidth,
        cursorRow * cellHeight,
        layout.cellWidth,
        cellHeight,
      );
      final ink = Color(snapshot.foreground.toARGB32());
      canvas.drawRect(
        rect,
        Paint()..color = ink.withValues(alpha: 0.28),
      );
      canvas.drawRect(
        rect,
        Paint()
          ..color = ink
          ..style = PaintingStyle.stroke
          ..strokeWidth = math.max(1, layout.cellWidth * 0.08),
      );
    }
  }

  @override
  bool shouldRepaint(covariant _TerminalPainter oldDelegate) =>
      !identical(oldDelegate.terminal, terminal) ||
      !identical(oldDelegate.scroll, scroll) ||
      oldDelegate.viewport != viewport ||
      oldDelegate.layout.fontSize != layout.fontSize ||
      oldDelegate.settled != settled ||
      oldDelegate.selection != selection ||
      oldDelegate.selectionColor != selectionColor;
}

/// The renderer, selection and hit testing share the same projected coordinates.
/// Only mouse reports and copied text are mapped back to the source grid.
final class _WrappedTerminal implements RawTerminal, SnapshotSource {
  _WrappedTerminal(this.original, this.source, this.columns);

  final RawTerminal original;
  final SnapshotSource source;
  int columns;
  WrappedGrid? _grid;

  WrappedGrid get grid => _grid ??= WrappedGrid(
        source.captureWindow(firstRow: 0, rows: original.totalRows), columns);

  void update(int value) {
    if (columns == value) return;
    columns = value;
    invalidate();
  }

  void invalidate() => _grid = null;

  @override
  int get cols => grid.cols;
  @override
  int get totalRows => grid.rows.length;
  @override
  int get scrollbackRows => grid.starts.isEmpty ? 0 :
      grid.displayPoint(GridPoint(original.scrollbackRows, 0)).row;
  @override
  int get rows => totalRows - scrollbackRows;
  @override
  bool get mouseTracking => original.mouseTracking;
  @override
  String visibleText() => original.visibleText();
  @override
  Uint8List encodeKey(RawKey key, {bool ctrl = false, bool alt = false, bool shift = false}) =>
      original.encodeKey(key, ctrl: ctrl, alt: alt, shift: shift);
  @override
  void addListener(VoidCallback listener) => original.addListener(listener);
  @override
  void removeListener(VoidCallback listener) => original.removeListener(listener);
  @override
  TerminalSnapshot captureWindow({required int firstRow, required int rows}) => grid.window(firstRow, rows);
}
