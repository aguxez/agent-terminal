/// Wheel events for a pane whose program owns its scrolling.
///
/// A full-screen agent (Hermes's TUI, Claude Code, Codex) takes the mouse wheel
/// and scrolls its own history, so the app has nothing local to scroll: it has
/// to send the wheel. The wire shape is SGR mouse reporting, as a desktop
/// terminal sends it.
library;

import 'dart:convert';
import 'dart:typed_data';

/// Turns a finger's vertical travel into wheel notches.
///
/// One notch per [rowsPerNotch] rows of travel, and the leftover is carried to
/// the next move event so a slow drag scrolls as far as a fast one. A notch is
/// a row by default, because that is what a full-screen agent scrolls for one:
/// the text then follows the finger. The finger moving *down* is wheel up, the
/// way a phone scrolls naturally.
final class WheelDrag {
  WheelDrag({this.rowsPerNotch = 1})
      : assert(rowsPerNotch > 0, 'a notch takes some travel');

  /// Finger travel, in rows, that is one notch.
  final double rowsPerNotch;

  double _carried = 0;

  /// Notches for this move event: +1 for wheel up (the finger moved down), -1
  /// for wheel down. The remainder stays for the next event.
  List<int> travel(double dy, double cellHeight) {
    if (cellHeight <= 0) return const <int>[];
    _carried += dy / cellHeight / rowsPerNotch;
    final notches = _carried.truncate();
    _carried -= notches;
    return <int>[
      for (var i = 0; i < notches.abs(); i++) notches.isNegative ? -1 : 1,
    ];
  }

  /// The fingers changed hands (a drag was cancelled): start from a clean slate.
  void reset() => _carried = 0;
}

/// `CSI < 64 ; col ; row M` for one wheel notch: 64 is up, 65 down. Cells are
/// 1-based and clamped to a [cols] × [rows] grid, as a mouse report must be.
Uint8List sgrWheel({
  required bool up,
  required int col,
  required int row,
  required int cols,
  required int rows,
}) {
  final c = _cell(col, cols);
  final r = _cell(row, rows);
  return Uint8List.fromList(utf8.encode('\x1b[<${up ? 64 : 65};$c;${r}M'));
}

int _cell(int value, int count) {
  if (count <= 1) return 1;
  final index = value < 0 ? 0 : (value > count - 1 ? count - 1 : value);
  return index + 1;
}
