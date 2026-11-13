import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/services.dart';

import '../../at_native.dart';
import 'layout.dart';
import 'palette.dart';
import 'selection.dart';
import 'snapshot.dart';
import 'wheel.dart';

const String _family = 'GeistMono';
const String _package = 'at_native';
const double _lineHeightPerEm = 1.3;

TerminalLayout _layoutFor(double width, int cols) => layoutTerminal(
      availableWidth: math.max(width, 1),
      cols: math.max(cols, 1),
      advancePerEm: _advancePerEm(),
      lineHeightPerEm: _lineHeightPerEm,
    );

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

/// The raw view: the grid in Geist Mono across the full width, its whole
/// history reachable by a one-finger drag the way a native terminal scrolls.
///
/// A program that takes the mouse wheel (a full-screen agent TUI) scrolls its
/// own history, so a drag there becomes wheel events for the pane instead.
///
/// Text is selected the way the zen view's is: a hold picks the word under the
/// finger and drags out from it, handles adjust either end, and the toolbar
/// copies. The selection stays local; nothing of it reaches the pane.
class TerminalView extends StatefulWidget {
  const TerminalView({super.key, required this.terminal, this.onSend});

  final RawTerminal terminal;

  /// Bytes for the pane. Only a mouse-tracking program's wheel events use it;
  /// without it such a drag sends nothing.
  final ValueChanged<Uint8List>? onSend;

  @override
  State<TerminalView> createState() => _TerminalViewState();
}

class _TerminalViewState extends State<TerminalView> {
  final _scroll = ScrollController();
  final _wheel = WheelDrag();
  final _runs = _RunCache();

  late int _cols = widget.terminal.cols;
  late int _rows = widget.terminal.rows;
  late int _total = widget.terminal.totalRows;
  late bool _mouse = widget.terminal.mouseTracking;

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
    WidgetsBinding.instance.addPostFrameCallback((_) => _toBottom());
  }

  @override
  void didUpdateWidget(TerminalView old) {
    super.didUpdateWidget(old);
    if (identical(old.terminal, widget.terminal)) return;
    old.terminal.removeListener(_onTerminal);
    widget.terminal.addListener(_onTerminal);
    _runs.clear();
    _clearSelection();
    _follow = true;
    _cols = widget.terminal.cols;
    _rows = widget.terminal.rows;
    _total = widget.terminal.totalRows;
    _mouse = widget.terminal.mouseTracking;
    WidgetsBinding.instance.addPostFrameCallback((_) => _toBottom());
  }

  @override
  void dispose() {
    widget.terminal.removeListener(_onTerminal);
    _menu.remove();
    _runs.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// Only the geometry the view lays out on changes here; content repaints
  /// through the painter's own listener.
  void _onTerminal() {
    final terminal = widget.terminal;
    final total = terminal.totalRows;
    final mouse = terminal.mouseTracking;
    final shrank = total < _total;
    if (terminal.cols == _cols &&
        terminal.rows == _rows &&
        total == _total &&
        mouse == _mouse) {
      if (_follow || mouse) _scheduleBottom();
      return;
    }
    setState(() {
      _cols = terminal.cols;
      _rows = terminal.rows;
      _total = total;
      _mouse = mouse;
      // Rows it named may be gone or hold other text now.
      if (shrank || terminal.cols != _selectionCols) _dropSelection();
    });
    // A program that takes the wheel owns the screen: there is no history to
    // stay parked on, so land on the live screen.
    if (mouse || _follow) {
      _scheduleBottom();
    } else if (shrank) {
      // herdr's history was rewritten and the view clamped to its new bottom:
      // it follows the live screen from there again.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scroll.hasClients) return;
        if (_scroll.position.extentAfter <= 1) _follow = true;
      });
    }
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

  int _selectionCols = 0;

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
    _selectionCols = widget.terminal.cols;
    setState(() => _selection = selection);
  }

  double get _offset => _scroll.hasClients ? _scroll.position.pixels : 0;

  /// The cell under [local], a point in the view's box.
  GridPoint _cellAt(Offset local, TerminalLayout layout) {
    final row = ((local.dy + _offset) / layout.cellHeight).floor();
    final col = (local.dx / layout.cellWidth).floor();
    return GridPoint(
      row.clamp(0, math.max(widget.terminal.totalRows - 1, 0)),
      col.clamp(0, math.max(widget.terminal.cols - 1, 0)),
    );
  }

  /// Cells of rows [first, first + count), by absolute row.
  Map<int, List<String?>> _cells(int first, int count) {
    final ref = widget.terminal;
    if (ref is! SnapshotSource) return const <int, List<String?>>{};
    final source = ref as SnapshotSource;
    final snapshot = source.captureWindow(firstRow: first, rows: count);
    return <int, List<String?>>{
      for (var i = 0; i < snapshot.rowsData.length; i++)
        snapshot.topRow + i: rowCells(snapshot.rowsData[i], ref.cols),
    };
  }

  void _holdStart(LongPressStartDetails details, TerminalLayout layout) {
    if (widget.terminal is! SnapshotSource || Overlay.maybeOf(context) == null) {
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
      row.clamp(0, math.max(widget.terminal.totalRows - 1, 0)),
      col.clamp(0, math.max(widget.terminal.cols - 1, 0)),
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
    final layout = _layoutFor(box.size.width, widget.terminal.cols);
    final top = selection.start.row * layout.cellHeight - _offset;
    final bottom = (selection.end.row + 1) * layout.cellHeight - _offset;
    final x = selection.start.row == selection.end.row
        ? (selection.start.col + selection.end.col + 1) / 2 * layout.cellWidth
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
    final text = selectedText(
      selection,
      widget.terminal.cols,
      (row) => rows[row] ?? const <String?>[],
    );
    unawaited(Clipboard.setData(ClipboardData(text: text)));
    _clearSelection();
  }

  void _selectAll() {
    final total = widget.terminal.totalRows;
    if (total <= 0) return;
    _menu.remove();
    _select(GridSelection(
      const GridPoint(0, 0),
      GridPoint(total - 1, math.max(widget.terminal.cols - 1, 0)),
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
      final point = _handlePoint(at, layout, start: start) - Offset(0, _offset);
      // A handle whose row is scrolled out of the view is not drawn.
      if (point.dy < layout.cellHeight / 2 || point.dy > height + layout.cellHeight / 2) {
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
    final notches = _wheel.travel(details.delta.dy, layout.cellHeight);
    if (send == null || notches.isEmpty) return;
    final cols = math.max(widget.terminal.cols, 1);
    final rows = math.max(widget.terminal.rows, 1);
    final top = _scroll.hasClients ? _scroll.position.pixels ~/ layout.cellHeight : 0;
    final col = details.localPosition.dx ~/ layout.cellWidth;
    // Mouse reports address the live screen, below any scrollback.
    final row = top +
        details.localPosition.dy ~/ layout.cellHeight -
        widget.terminal.scrollbackRows;
    final bytes = BytesBuilder(copy: false);
    for (final notch in notches) {
      bytes.add(
        sgrWheel(up: notch > 0, col: col, row: row, cols: cols, rows: rows),
      );
    }
    send(bytes.takeBytes());
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final selectionColor = DefaultSelectionStyle.of(context).selectionColor ??
            const Color(0x6633B5E5);
        final width = constraints.maxWidth;
        final height = constraints.maxHeight;
        final layout = _layoutFor(width, _cols);
        final content = layout.cellHeight * math.max(_total, 1);
        final scroll = SingleChildScrollView(
          controller: _scroll,
          // A terminal's history has ends; it does not spring back.
          physics: _mouse
              ? const NeverScrollableScrollPhysics()
              : const ClampingScrollPhysics(),
          child: SizedBox(
            width: width,
            height: math.max(content, height),
            child: CustomPaint(
              painter: _TerminalPainter(
                terminal: widget.terminal,
                scroll: _scroll,
                runs: _runs,
                viewport: height,
                selection: _selection,
                selectionColor: selectionColor,
              ),
            ),
          ),
        );
        final list = NotificationListener<UserScrollNotification>(
          onNotification: _onUserScroll,
          child: scroll,
        );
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
          child: list,
        );
        // Handles hang below their row, past the view's bottom edge when the
        // selection ends on the last row, so they live in the overlay where
        // the whole handle takes touches. Without an overlay there is nothing
        // to draw a toolbar in either, so the view only scrolls.
        if (Overlay.maybeOf(context) == null) return view;
        return OverlayPortal(
          controller: _portal,
          overlayChildBuilder: (context) => ListenableBuilder(
            listenable: _scroll,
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
  TerminalLayout _layout = const TerminalLayout(
    fontSize: 12,
    cellWidth: 7,
    cellHeight: 15,
  );
  double _width = 0;
  int _cols = 0;
  int _version = -1;

  TerminalLayout layout(double width, int cols) {
    if (width != _width || cols != _cols) {
      _width = width;
      _cols = cols;
      _layout = _layoutFor(width, cols);
      clear();
    }
    return _layout;
  }

  void absorb(TerminalSnapshot snapshot) {
    if (snapshot.version != _version) {
      _version = snapshot.version;
      clear();
    }
    for (var i = 0; i < snapshot.rowsData.length; i++) {
      final absolute = snapshot.topRow + i;
      final cells = snapshot.rowsData[i];
      // Within one version a row's content is fixed, whichever window read it,
      // so a fling lays out only the rows it brings into view.
      _rows[absolute] = _rows.remove(absolute) ?? _LaidRow(cells, _layout);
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
    required this.viewport,
    required this.selection,
    required this.selectionColor,
  }) : super(repaint: Listenable.merge(<Listenable>[terminal, scroll]));

  final RawTerminal terminal;
  final ScrollController scroll;
  final _RunCache runs;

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
    final layout = runs.layout(size.width, ref.cols);
    final cellHeight = layout.cellHeight;
    final offset = scroll.hasClients ? scroll.position.pixels : 0.0;
    final firstRow = offset <= 0 ? 0 : (offset / cellHeight).floor();
    final visible = (viewport / cellHeight).ceil() + 2;
    final snapshot = source.captureWindow(firstRow: firstRow, rows: visible);
    runs.absorb(snapshot);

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
        if (drawn <= 0 || (drawn - run.span).abs() < 0.5) {
          run.text.paint(canvas, Offset(run.x, y + textTop));
          continue;
        }
        canvas
          ..save()
          ..translate(run.x, y + textTop)
          ..scale(run.span / drawn, 1);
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
      oldDelegate.selection != selection ||
      oldDelegate.selectionColor != selectionColor;
}
