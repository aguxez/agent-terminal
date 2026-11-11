import 'dart:convert';
import 'dart:ffi';
import 'dart:ui' show Color;

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import '../../at_native.dart';
import '../terminal/palette.dart' as palette;
import '../terminal/snapshot.dart';
import 'ghostty_bindings.dart';

/// The grid behind [RawTerminal]: one libghostty-vt terminal plus a render
/// state that is read on demand and cached until the next write.
final class RawTerminalImpl extends ChangeNotifier
    implements RawTerminal, SnapshotSource {
  RawTerminalImpl(this._lib, {required int cols, required int rows})
      : _cols = cols,
        _rows = rows {
    _handle = _newTerminal(cols, rows);
    _renderState = _newHandle(_lib.renderStateNew);
    _rowIterator = _newHandle(_lib.rowIteratorNew);
    _cells = _newHandle(_lib.rowCellsNew);
    _keyEncoder = _newHandle(_lib.keyEncoderNew);
    _keyEvent = _newHandle(_lib.keyEventNew);
    _style = calloc<GhosttyStyle>();
    _style.ref.size = sizeOf<GhosttyStyle>();
    _utf8 = calloc<Uint8>(_utf8Capacity);
    _buffer = calloc<GhosttyBuffer>();
    _writeBuf = calloc<Uint8>(_writeCapacity);
    _written = calloc<Size>();
    _outBuf = calloc<Uint8>(128);
  }

  final GhosttyLibrary _lib;
  late final TerminalHandle _handle;
  late final RenderStateHandle _renderState;
  late final RowIteratorHandle _rowIterator;
  late final RowCellsHandle _cells;
  late final KeyEncoderHandle _keyEncoder;
  late final KeyEventHandle _keyEvent;
  late final Pointer<GhosttyStyle> _style;
  late Pointer<Uint8> _utf8;
  late final Pointer<GhosttyBuffer> _buffer;
  late Pointer<Uint8> _writeBuf;
  late final Pointer<Size> _written;
  late final Pointer<Uint8> _outBuf;
  int _utf8Capacity = 64;
  int _writeCapacity = 4096;

  int _cols;
  int _rows;
  TerminalSnapshot? _cache;
  bool _disposed = false;
  final Map<(int, int, int), CellStyle> _styles = <(int, int, int), CellStyle>{};

  static const CellStyle _defaultStyle = CellStyle(
    fg: Color(palette.terminalForeground),
    bg: Color(palette.terminalBackground),
  );

  @override
  int get cols => _cols;

  @override
  int get rows => _rows;

  TerminalHandle _newTerminal(int cols, int rows) {
    final out = calloc<Pointer<Void>>();
    try {
      final options = calloc<GhosttyTerminalOptions>();
      try {
        options.ref
          ..cols = cols
          ..rows = rows
          ..maxScrollback = 0;
        final result = _lib.terminalNew(nullptr, out, options.ref);
        if (result != ghosttySuccess) {
          throw StateError('ghostty_terminal_new failed: $result');
        }
        return out.value;
      } finally {
        calloc.free(options);
      }
    } finally {
      calloc.free(out);
    }
  }

  Pointer<Void> _newHandle(
    int Function(Pointer<Void>, Pointer<Pointer<Void>>) create,
  ) {
    final out = calloc<Pointer<Void>>();
    try {
      final result = create(nullptr, out);
      if (result != ghosttySuccess) {
        throw StateError('libghostty-vt: create failed: $result');
      }
      return out.value;
    } finally {
      calloc.free(out);
    }
  }

  /// Feeds VT bytes from osewa into the terminal. Callers are on the main
  /// isolate (osewa callbacks are listeners), so no locking is needed.
  void write(Uint8List bytes) {
    if (_disposed || bytes.isEmpty) return;
    _ensureWriteCapacity(bytes.length);
    _writeBuf.asTypedList(bytes.length).setAll(0, bytes);
    _lib.terminalVtWrite(_handle, _writeBuf, bytes.length);
    _cache = null;
    notifyListeners();
  }

  void _ensureWriteCapacity(int length) {
    if (length <= _writeCapacity) return;
    var capacity = _writeCapacity;
    while (capacity < length) {
      capacity *= 2;
    }
    calloc.free(_writeBuf);
    _writeBuf = calloc<Uint8>(capacity);
    _writeCapacity = capacity;
  }

  void resize(int cols, int rows) {
    if (_disposed || (cols == _cols && rows == _rows)) return;
    _cols = cols;
    _rows = rows;
    final result = _lib.terminalResize(_handle, cols, rows, 0, 0);
    if (result != ghosttySuccess) {
      debugPrint('at_native: ghostty_terminal_resize failed: $result');
    }
    _cache = null;
    notifyListeners();
  }

  @override
  String visibleText() {
    if (_disposed) return '';
    final outFormatter = calloc<Pointer<Void>>();
    final options = calloc<GhosttyFormatterTerminalOptions>();
    final outPtr = calloc<Pointer<Uint8>>();
    final outLen = calloc<Size>();
    try {
      options.ref
        ..size = sizeOf<GhosttyFormatterTerminalOptions>()
        ..emit = formatterFormatPlain
        ..unwrap = false
        ..trim = true;
      options.ref.extra.size = sizeOf<GhosttyFormatterTerminalExtra>();
      options.ref.extra.screen.size = sizeOf<GhosttyFormatterScreenExtra>();
      var result = _lib.formatterNew(
        nullptr,
        outFormatter,
        _handle,
        options.ref,
      );
      if (result != ghosttySuccess) return '';
      final formatter = outFormatter.value;
      try {
        result = _lib.formatterFormatAlloc(
          formatter,
          nullptr,
          outPtr,
          outLen,
        );
        if (result != ghosttySuccess) return '';
        final bytes = outPtr.value.asTypedList(outLen.value);
        return utf8.decode(bytes, allowMalformed: true);
      } finally {
        if (outPtr.value != nullptr) _lib.free(nullptr, outPtr.value, outLen.value);
        _lib.formatterFree(formatter);
      }
    } finally {
      calloc.free(outFormatter);
      calloc.free(options);
      calloc.free(outPtr);
      calloc.free(outLen);
    }
  }

  @override
  Uint8List encodeKey(
    RawKey key, {
    bool ctrl = false,
    bool alt = false,
    bool shift = false,
  }) {
    if (_disposed) return Uint8List(0);
    var mods = 0;
    if (shift) mods |= modsShift;
    if (ctrl) mods |= modsCtrl;
    if (alt) mods |= modsAlt;
    _lib.keyEncoderSetoptFromTerminal(_keyEncoder, _handle);
    _lib.keyEventSetAction(_keyEvent, keyActionPress);
    _lib.keyEventSetKey(_keyEvent, _keyCode(key));
    _lib.keyEventSetMods(_keyEvent, mods);
    final result = _lib.keyEncoderEncode(
      _keyEncoder,
      _keyEvent,
      _outBuf,
      128,
      _written,
    );
    if (result != ghosttySuccess) {
      debugPrint('at_native: key encode failed: $result');
      return Uint8List(0);
    }
    return Uint8List.fromList(_outBuf.asTypedList(_written.value));
  }

  // GhosttyKey values from ghostty/vt/key/event.h at the pinned commit.
  static int _keyCode(RawKey key) => switch (key) {
        RawKey.enter => 58,
        RawKey.backspace => 53,
        RawKey.tab => 64,
        RawKey.escape => 120,
        RawKey.up => 78,
        RawKey.down => 75,
        RawKey.left => 76,
        RawKey.right => 77,
        RawKey.home => 71,
        RawKey.end => 69,
        RawKey.pageUp => 74,
        RawKey.pageDown => 73,
        RawKey.delete => 68,
      };

  /// The visible grid, rebuilt after each write and reused between paints.
  @override
  TerminalSnapshot captureSnapshot() {
    final cached = _cache;
    if (cached != null) return cached;

    final result = _lib.renderStateUpdate(_renderState, _handle);
    if (result != ghosttySuccess) {
      throw StateError('ghostty_render_state_update failed: $result');
    }

    final ints = calloc<Uint16>();
    try {
      _lib.renderStateGet(_renderState, dataCols, ints.cast());
      final cols = ints.value;
      _lib.renderStateGet(_renderState, dataRows, ints.cast());
      final rows = ints.value;

      final iteratorPtr = calloc<Pointer<Void>>();
      final cellsPtr = calloc<Pointer<Void>>();
      final rowsData = <List<CellRun>>[];
      try {
        // ghostty populates the handles it is given; an empty slot is a null handle.
        iteratorPtr.value = _rowIterator;
        cellsPtr.value = _cells;
        _lib.renderStateGet(_renderState, dataRowIterator, iteratorPtr.cast());
        final iter = iteratorPtr.value;
        var rowIndex = 0;
        while (_lib.rowIteratorNext(iter)) {
          _lib.rowGet(iter, rowDataCells, cellsPtr.cast());
          final cells = cellsPtr.value;
          final list = <Cell>[];
          var col = 0;
          var wideTailCol = -1;
          var previousWidth = 1;
          while (_lib.rowCellsNext(cells)) {
            final text = _readCellText(cells);
            if (text.isEmpty && col == wideTailCol && previousWidth == 2) {
              col += previousWidth;
              previousWidth = 1;
              wideTailCol = -1;
              continue;
            }
            final style = _readCellStyle(cells);
            final width = text.isEmpty ? 1 : cellWidth(text.runes.first);
            list.add(Cell(col: col, text: text.isEmpty ? ' ' : text, style: style, width: width));
            previousWidth = width;
            wideTailCol = width == 2 ? col + 1 : -1;
            col += width;
          }
          rowsData.add(buildRuns(list));
          rowIndex++;
          if (rowIndex >= rows) break;
        }
      } finally {
        calloc.free(iteratorPtr);
        calloc.free(cellsPtr);
      }

      final cursorVisible = _readBool(dataCursorVisible);
      final cursorInViewport = _readBool(dataCursorViewportHasValue);
      int? cursorCol;
      int? cursorRow;
      if (cursorInViewport) {
        cursorCol = _readUint16(dataCursorViewportX);
        cursorRow = _readUint16(dataCursorViewportY);
      }

      final snapshot = TerminalSnapshot(
        cols: cols,
        rows: rows,
        rowsData: rowsData,
        cursorCol: cursorCol,
        cursorRow: cursorRow,
        cursorVisible: cursorVisible,
        background: const Color(palette.terminalBackground),
        foreground: const Color(palette.terminalForeground),
      );
      _cache = snapshot;
      return snapshot;
    } finally {
      calloc.free(ints);
    }
  }

  bool _readBool(int kind) {
    final out = calloc<Bool>();
    try {
      _lib.renderStateGet(_renderState, kind, out.cast());
      return out.value;
    } finally {
      calloc.free(out);
    }
  }

  int _readUint16(int kind) {
    final out = calloc<Uint16>();
    try {
      _lib.renderStateGet(_renderState, kind, out.cast());
      return out.value;
    } finally {
      calloc.free(out);
    }
  }

  String _readCellText(RowCellsHandle cells) {
    _buffer.ref
      ..ptr = _utf8
      ..cap = _utf8Capacity
      ..len = 0;
    var result = _lib.rowCellsGet(cells, cellGraphemesUtf8, _buffer.cast());
    if (result == ghosttyOutOfSpace) {
      final needed = _buffer.ref.len;
      if (needed > _utf8Capacity) {
        calloc.free(_utf8);
        _utf8Capacity = needed * 2;
        _utf8 = calloc<Uint8>(_utf8Capacity);
      }
      _buffer.ref
        ..ptr = _utf8
        ..cap = _utf8Capacity
        ..len = 0;
      result = _lib.rowCellsGet(cells, cellGraphemesUtf8, _buffer.cast());
    }
    if (result != ghosttySuccess) return '';
    final len = _buffer.ref.len;
    if (len == 0) return '';
    return utf8.decode(_utf8.asTypedList(len), allowMalformed: true);
  }

  CellStyle _readCellStyle(RowCellsHandle cells) {
    final result = _lib.rowCellsGet(cells, cellStyle, _style.cast());
    if (result != ghosttySuccess) return _defaultStyle;
    final style = _style.ref;
    final fg = palette.resolveStyleColor(
      style.fgColor.tag,
      style.fgColor.value.palette,
      _rgb(style.fgColor),
      palette.terminalForeground,
    );
    final bg = palette.resolveStyleColor(
      style.bgColor.tag,
      style.bgColor.value.palette,
      _rgb(style.bgColor),
      palette.terminalBackground,
    );
    final key = (
      fg,
      bg,
      (style.bold ? 1 : 0) | (style.italic ? 2 : 0) | (style.inverse ? 4 : 0),
    );
    final cached = _styles[key];
    if (cached != null) return cached;
    var resolved = CellStyle(
      fg: Color(fg),
      bg: Color(bg),
      bold: style.bold,
      italic: style.italic,
    );
    if (style.inverse) resolved = resolved.inverted;
    if (_styles.length > 512) _styles.clear();
    _styles[key] = resolved;
    return resolved;
  }

  static int _rgb(GhosttyStyleColor color) {
    final rgb = color.value.rgb;
    return (rgb.r << 16) | (rgb.g << 8) | rgb.b;
  }

  bool get isDisposed => _disposed;

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _cache = null;
    _lib.rowCellsFree(_cells);
    _lib.rowIteratorFree(_rowIterator);
    _lib.renderStateFree(_renderState);
    _lib.keyEventFree(_keyEvent);
    _lib.keyEncoderFree(_keyEncoder);
    _lib.terminalFree(_handle);
    calloc.free(_style);
    calloc.free(_utf8);
    calloc.free(_buffer);
    calloc.free(_writeBuf);
    calloc.free(_written);
    calloc.free(_outBuf);
    super.dispose();
  }
}
