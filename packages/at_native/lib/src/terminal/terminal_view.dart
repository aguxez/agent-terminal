import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../at_native.dart';
import 'layout.dart';
import 'palette.dart';
import 'snapshot.dart';

/// The raw view: the grid in Geist Mono, scaled to fit the available width and
/// height, repainted only when the terminal changes.
class TerminalView extends StatelessWidget {
  const TerminalView({super.key, required this.terminal});

  final RawTerminal terminal;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) => CustomPaint(
        size: Size(constraints.maxWidth, constraints.maxHeight),
        painter: TerminalPainter(terminal),
      ),
    );
  }
}

class TerminalPainter extends CustomPainter {
  TerminalPainter(this.terminal) : super(repaint: terminal);

  final RawTerminal terminal;

  static const String _family = 'GeistMono';
  static const String _package = 'at_native';
  static const double _lineHeightPerEm = 1.3;

  TerminalSnapshot? _snapshot;
  List<TextPainter>? _rows;
  double _cellWidth = 0;
  double _cellHeight = 0;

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
    if (!identical(snapshot, _snapshot) || _rows == null) {
      _snapshot = snapshot;
      _layoutRows(snapshot, size);
    }
    _paintSnapshot(canvas, snapshot);
  }

  void _layoutRows(TerminalSnapshot snapshot, Size size) {
    final em = _emMetrics();
    final layout = layoutTerminal(
      availableWidth: math.max(size.width, 1),
      availableHeight: math.max(size.height, 1),
      cols: snapshot.cols,
      rows: snapshot.rows,
      advancePerEm: em.advance,
      lineHeightPerEm: _lineHeightPerEm,
    );
    _cellWidth = layout.cellWidth;
    _cellHeight = layout.cellHeight;
    final fontSize = layout.fontSize;
    final painterHeight = fontSize;
    _rows = <TextPainter>[
      for (final runs in snapshot.rowsData)
        TextPainter(
          text: TextSpan(
            children: <InlineSpan>[
              for (final run in runs)
                if (!run.isBlank)
                  TextSpan(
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
                  )
                else
                  TextSpan(
                    text: run.text,
                    style: TextStyle(
                      fontFamily: _family,
                      package: _package,
                      fontSize: fontSize,
                      height: 1,
                    ),
                  ),
            ],
          ),
          textDirection: TextDirection.ltr,
          maxLines: 1,
        )..layout(),
    ];
    _textHeight = painterHeight;
  }

  double _textHeight = 12;

  void _paintSnapshot(Canvas canvas, TerminalSnapshot snapshot) {
    final background = Paint()..color = Color(snapshot.background.toARGB32());
    canvas.drawRect(Offset.zero & Size(_cellWidth * snapshot.cols, _cellHeight * snapshot.rows), background);

    final fill = Paint();
    for (var row = 0; row < snapshot.rowsData.length; row++) {
      final y = row * _cellHeight;
      for (final run in snapshot.rowsData[row]) {
        final bg = Color(run.style.bg.toARGB32());
        if (bg != snapshot.background) {
          fill.color = bg;
          canvas.drawRect(
            Rect.fromLTWH(
              run.startCol * _cellWidth,
              y,
              (run.endCol - run.startCol) * _cellWidth,
              _cellHeight,
            ),
            fill,
          );
        }
      }
      final painter = _rows?[row];
      if (painter == null) continue;
      painter.paint(
        canvas,
        Offset(0, y + (_cellHeight - _textHeight) / 2),
      );
    }

    if (snapshot.cursorVisible &&
        snapshot.cursorCol != null &&
        snapshot.cursorRow != null &&
        snapshot.cursorRow! < snapshot.rows) {
      final rect = Rect.fromLTWH(
        snapshot.cursorCol! * _cellWidth,
        snapshot.cursorRow! * _cellHeight,
        _cellWidth,
        _cellHeight,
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
          ..strokeWidth = math.max(1, _cellWidth * 0.08),
      );
    }
  }

  @override
  bool shouldRepaint(covariant TerminalPainter oldDelegate) =>
      !identical(oldDelegate.terminal, terminal);

  static _EmMetrics? _emCache;

  static _EmMetrics _emMetrics() {
    final cached = _emCache;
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
    final metrics = _EmMetrics(painter.width / 100 / 100);
    _emCache = metrics;
    return metrics;
  }

}

final class _EmMetrics {
  const _EmMetrics(this.advance);

  /// Advance width per em (a fraction of the font size).
  final double advance;
}
