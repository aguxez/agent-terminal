/// XTWINOPS resize requests (`CSI 8 ; rows ; cols t`) in VT output. The pane
/// mirror sends one when the pane's grid differs from the session's.
library;

import 'dart:typed_data';

/// A chunk of VT output: bytes to feed, or a size to take before the rest.
sealed class OutputPiece {
  const OutputPiece();
}

final class OutputBytes extends OutputPiece {
  const OutputBytes(this.bytes);
  final Uint8List bytes;
}

final class ResizeRequest extends OutputPiece {
  const ResizeRequest({required this.cols, required this.rows});
  final int cols;
  final int rows;

  @override
  bool operator ==(Object other) =>
      other is ResizeRequest && other.cols == cols && other.rows == rows;

  @override
  int get hashCode => Object.hash(cols, rows);
}

const int _esc = 0x1b;
const int _bracket = 0x5b;
const int _semicolon = 0x3b;
const int _t = 0x74;
const int _maxCells = 1000;

/// Splits [bytes] around each complete resize request, in order. A request
/// cut across two chunks is fed as plain bytes (the terminal ignores it); the
/// mirror asks again.
List<OutputPiece> splitResizeRequests(Uint8List bytes) {
  final pieces = <OutputPiece>[];
  var start = 0;
  var i = 0;
  while (i < bytes.length) {
    final match = _matchAt(bytes, i);
    if (match == null) {
      i++;
      continue;
    }
    if (i > start) pieces.add(OutputBytes(Uint8List.sublistView(bytes, start, i)));
    pieces.add(match.request);
    i = match.end;
    start = i;
  }
  if (start < bytes.length) {
    pieces.add(OutputBytes(Uint8List.sublistView(bytes, start)));
  }
  return pieces;
}

({ResizeRequest request, int end})? _matchAt(Uint8List bytes, int at) {
  if (bytes[at] != _esc ||
      at + 1 >= bytes.length ||
      bytes[at + 1] != _bracket) {
    return null;
  }
  final params = <int>[];
  var value = -1;
  for (var i = at + 2; i < bytes.length; i++) {
    final b = bytes[i];
    if (b >= 0x30 && b <= 0x39) {
      value = (value < 0 ? 0 : value) * 10 + (b - 0x30);
      if (value > 99999) return null;
    } else if (b == _semicolon) {
      if (value < 0) return null;
      params.add(value);
      value = -1;
    } else if (b == _t) {
      if (value < 0) return null;
      params.add(value);
      if (params.length != 3 || params[0] != 8) return null;
      final rows = params[1];
      final cols = params[2];
      if (rows < 1 || cols < 1 || rows > _maxCells || cols > _maxCells) {
        return null;
      }
      return (request: ResizeRequest(cols: cols, rows: rows), end: i + 1);
    } else {
      return null;
    }
  }
  return null;
}
