import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../at_native.dart';
import 'layout.dart';
import 'palette.dart';
import 'snapshot.dart';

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

/// The raw view: the grid in Geist Mono across the full width, repainted only
/// when the terminal changes. A grid taller than the view scrolls and opens at
/// its last row, where the prompt is.
class TerminalView extends StatefulWidget {
  const TerminalView({super.key, required this.terminal});

  final RawTerminal terminal;

  @override
  State<TerminalView> createState() => _TerminalViewState();
}

class _TerminalViewState extends State<TerminalView> {
  late TerminalPainter _painter = TerminalPainter(widget.terminal);
  late int _cols = widget.terminal.cols;
  late int _rows = widget.terminal.rows;

  @override
  void initState() {
    super.initState();
    widget.terminal.addListener(_onTerminal);
  }

  @override
  void didUpdateWidget(TerminalView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.terminal, widget.terminal)) return;
    oldWidget.terminal.removeListener(_onTerminal);
    widget.terminal.addListener(_onTerminal);
    _painter = TerminalPainter(widget.terminal);
    _cols = widget.terminal.cols;
    _rows = widget.terminal.rows;
  }

  @override
  void dispose() {
    widget.terminal.removeListener(_onTerminal);
    super.dispose();
  }

  /// Only a new grid size changes the layout; the painter repaints content.
  void _onTerminal() {
    final terminal = widget.terminal;
    if (terminal.cols == _cols && terminal.rows == _rows) return;
    setState(() {
      _cols = terminal.cols;
      _rows = terminal.rows;
    });
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final grid = _layoutFor(width, _cols).cellHeight * _rows;
        return SingleChildScrollView(
          reverse: true,
          child: CustomPaint(
            size: Size(width, math.max(grid, constraints.maxHeight)),
            painter: _painter,
          ),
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

class TerminalPainter extends CustomPainter {
  TerminalPainter(this.terminal) : super(repaint: terminal);

  final RawTerminal terminal;

  TerminalSnapshot? _snapshot;
  double _width = 0;
  List<List<_RunPaint>> _rows = const [];
  TerminalLayout _layout = const TerminalLayout(
    fontSize: 12,
    cellWidth: 7,
    cellHeight: 15,
  );

  @override
  void paint(Canvas canvas, Size size) {
    final terminalRef = terminal;
    if (terminalRef is! SnapshotSource) {
      canvas.drawRect(
        Offset.zero & size,
        Paint()..color = const Color(terminalBackground),
      );
      return;
    }
    // RawTerminal and SnapshotSource are unrelated interfaces, so the check
    // above cannot promote; the cast is what the check just proved.
    final source = terminalRef as SnapshotSource;
    final snapshot = source.captureSnapshot();
    if (!identical(snapshot, _snapshot) || size.width != _width) {
      _snapshot = snapshot;
      _width = size.width;
      _layoutRows(snapshot);
    }
    _paintSnapshot(canvas, size, snapshot);
  }

  void _layoutRows(TerminalSnapshot snapshot) {
    for (final row in _rows) {
      for (final run in row) {
        run.text.dispose();
      }
    }
    _layout = _layoutFor(_width, snapshot.cols);
    final fontSize = _layout.fontSize;
    _rows = <List<_RunPaint>>[
      for (final runs in snapshot.rowsData)
        <_RunPaint>[
          for (final run in runs)
            if (!run.isBlank)
              _RunPaint(
                x: run.startCol * _layout.cellWidth,
                span: (run.endCol - run.startCol) * _layout.cellWidth,
                text: TextPainter(
                  text: TextSpan(
                    text: run.text,
                    style: TextStyle(
                      fontFamily: _family,
                      package: _package,
                      fontSize: fontSize,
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
        ],
    ];
  }

  void _paintSnapshot(Canvas canvas, Size size, TerminalSnapshot snapshot) {
    final cellWidth = _layout.cellWidth;
    final cellHeight = _layout.cellHeight;
    canvas.drawRect(
      Offset.zero & size,
      Paint()..color = Color(snapshot.background.toARGB32()),
    );

    final fill = Paint();
    final textTop = (cellHeight - _layout.fontSize) / 2;
    for (var row = 0; row < snapshot.rowsData.length; row++) {
      final y = row * cellHeight;
      for (final run in snapshot.rowsData[row]) {
        final bg = Color(run.style.bg.toARGB32());
        if (bg != snapshot.background) {
          fill.color = bg;
          canvas.drawRect(
            Rect.fromLTWH(
              run.startCol * cellWidth,
              y,
              (run.endCol - run.startCol) * cellWidth,
              cellHeight,
            ),
            fill,
          );
        }
      }
      if (row >= _rows.length) continue;
      for (final run in _rows[row]) {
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

    if (snapshot.cursorVisible &&
        snapshot.cursorCol != null &&
        snapshot.cursorRow != null &&
        snapshot.cursorRow! < snapshot.rows) {
      final rect = Rect.fromLTWH(
        snapshot.cursorCol! * cellWidth,
        snapshot.cursorRow! * cellHeight,
        cellWidth,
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
          ..strokeWidth = math.max(1, cellWidth * 0.08),
      );
    }
  }

  @override
  bool shouldRepaint(covariant TerminalPainter oldDelegate) =>
      !identical(oldDelegate.terminal, terminal);
}
