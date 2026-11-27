import 'dart:convert';
import 'dart:ffi';
import 'dart:math' as math;
import 'dart:ui' show Color;

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import '../../at_native.dart';
import '../terminal/palette.dart' as palette;
import '../terminal/scroll_window.dart';
import '../terminal/snapshot.dart';
import 'ghostty_bindings.dart';

/// How much history the raw view keeps. The mirror re-pushes at most a
/// thousand lines when herdr's history is rewritten, so this holds several
/// rewrites plus everything a pane prints while it is open.
const int _maxScrollback = 10000;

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
    _scratch = calloc<Size>();
    _flag = calloc<Bool>();
    _cell = calloc<Uint16>();
    _scrollbar = calloc<GhosttyTerminalScrollbar>();
    _viewport = calloc<GhosttyTerminalScrollViewport>();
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
  late final Pointer<Size> _scratch;
  late final Pointer<Bool> _flag;
  late final Pointer<Uint16> _cell;
  late final Pointer<GhosttyTerminalScrollbar> _scrollbar;
  late final Pointer<GhosttyTerminalScrollViewport> _viewport;
  late final Pointer<Uint8> _outBuf;
  int _utf8Capacity = 64;
  int _writeCapacity = 4096;

  int _cols;
  int _rows;
  bool _disposed = false;
  final Map<(int, int, int), CellStyle> _styles = <(int, int, int), CellStyle>{};

  /// Bumped on every write and resize: a window read before it is stale.
  int _version = 0;
  TerminalSnapshot? _window;
  int _windowFirstRow = -1;
  int _windowRows = -1;

  /// The palette the cached window and styles were read under.
  int _paletteGeneration = palette.terminalPaletteGeneration;

  static CellStyle get _defaultStyle => CellStyle(
        fg: Color(palette.terminalForeground),
        bg: Color(palette.terminalBackground),
      );

  static Color get _background => Color(palette.terminalBackground);
  static Color get _foreground => Color(palette.terminalForeground);

  @override
  int get cols => _cols;

  @override
  int get rows => _rows;

  @override
  int get scrollbackRows => _terminalSize(terminalDataScrollbackRows);

  @override
  int get totalRows => _terminalSize(terminalDataTotalRows);

  @override
  bool get mouseTracking => _terminalBool(terminalDataMouseTracking);

  TerminalHandle _newTerminal(int cols, int rows) {
    final out = calloc<Pointer<Void>>();
    try {
      final options = calloc<GhosttyTerminalOptions>();
      try {
        options.ref
          ..cols = cols
          ..rows = rows
          ..maxScrollback = _maxScrollback;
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
    _changed();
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
    _changed();
    notifyListeners();
  }

  void _changed() {
    _version++;
    _window = null;
    _windowFirstRow = -1;
    _windowRows = -1;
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

  /// Rows [firstRow, firstRow + rows) of the scrollback plus the live screen,
  /// read by parking the terminal's viewport at each one and restoring it to
  /// the bottom, where the mirror's output expects it.
  @override
  TerminalSnapshot captureWindow({required int firstRow, required int rows}) {
    if (_paletteGeneration != palette.terminalPaletteGeneration) {
      // The app's theme changed: default colours and indexed ones resolve anew.
      _paletteGeneration = palette.terminalPaletteGeneration;
      _styles.clear();
      _version++;
      _window = null;
    }
    final cached = _window;
    if (cached != null && _windowFirstRow == firstRow && _windowRows == rows) {
      return cached;
    }
    final window = planRowWindow(
      firstRow: firstRow,
      rowCount: rows,
      screenRows: _rows,
      maxFirstRow: _maxFirstRow(),
    );
    final data = List<List<CellRun>?>.filled(window.count, null);
    for (final capture in window.captures) {
      _parkViewport(scrollViewportRow, capture);
      final result = _lib.renderStateUpdate(_renderState, _handle);
      if (result != ghosttySuccess) {
        throw StateError('ghostty_render_state_update failed: $result');
      }
      final read = _readViewportRows(_rows);
      for (var i = 0; i < read.length; i++) {
        final index = capture + i - window.topRow;
        if (index < 0 || index >= data.length) continue;
        data[index] ??= read[i];
      }
    }
    _parkViewport(scrollViewportBottom, 0);

    final snapshot = TerminalSnapshot(
      cols: _cols,
      topRow: window.topRow,
      version: _version,
      rowsData: <List<CellRun>>[
        for (final row in data) row ?? const <CellRun>[],
      ],
      cursorCol: _terminalUint16(terminalDataCursorX),
      cursorRow: _terminalUint16(terminalDataCursorY) + math.max(scrollbackRows, 0),
      cursorVisible: _terminalBool(terminalDataCursorVisible),
      background: _background,
      foreground: _foreground,
    );
    _window = snapshot;
    _windowFirstRow = firstRow;
    _windowRows = rows;
    return snapshot;
  }

  /// Where the terminal stops scrolling back: its scrollback depth. Read from
  /// the scrollbar, whose offset shares this row space.
  int _maxFirstRow() {
    if (_lib.terminalGet(_handle, terminalDataScrollbar, _scrollbar.cast()) ==
            ghosttySuccess &&
        _scrollbar.ref.total >= _scrollbar.ref.len) {
      return _scrollbar.ref.total - _scrollbar.ref.len;
    }
    return math.max(scrollbackRows, 0);
  }

  void _parkViewport(int tag, int row) {
    _viewport.ref.tag = tag;
    _viewport.ref.value.row = row;
    _lib.terminalScrollViewport(_handle, _viewport.ref);
  }

  /// The viewport's rows as runs, freshly merged from the parked position.
  List<List<CellRun>> _readViewportRows(int limit) {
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
        var afterWide = false;
        while (_lib.rowCellsNext(cells)) {
          final text = _readCellText(cells);
          // A wide character's spacer cell: its column is already counted
          // in the wide cell's width, so it adds nothing.
          if (text.isEmpty && afterWide) {
            afterWide = false;
            continue;
          }
          final style = _readCellStyle(cells);
          final width = text.isEmpty ? 1 : cellWidth(text.runes.first);
          list.add(Cell(col: col, text: text.isEmpty ? ' ' : text, style: style, width: width));
          afterWide = width == 2;
          col += width;
        }
        rowsData.add(buildRuns(list));
        rowIndex++;
        if (rowIndex >= limit) break;
      }
    } finally {
      calloc.free(iteratorPtr);
      calloc.free(cellsPtr);
    }
    return rowsData;
  }

  int _terminalSize(int kind) {
    _scratch.value = 0;
    final result = _lib.terminalGet(_handle, kind, _scratch.cast());
    return result == ghosttySuccess ? _scratch.value : 0;
  }

  bool _terminalBool(int kind) {
    _flag.value = false;
    final result = _lib.terminalGet(_handle, kind, _flag.cast());
    return result == ghosttySuccess && _flag.value;
  }

  int _terminalUint16(int kind) {
    _cell.value = 0;
    final result = _lib.terminalGet(_handle, kind, _cell.cast());
    return result == ghosttySuccess ? _cell.value : 0;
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
    _window = null;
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
    calloc.free(_scratch);
    calloc.free(_flag);
    calloc.free(_cell);
    calloc.free(_scrollbar);
    calloc.free(_viewport);
    calloc.free(_outBuf);
    super.dispose();
  }
}
