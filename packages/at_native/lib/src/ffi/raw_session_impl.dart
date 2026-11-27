import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import '../../at_native.dart';
import '../terminal/palette.dart' as palette;
import '../terminal/resize_request.dart';
import 'bridge.dart';
import 'native_registry.dart';
import 'osewa_bindings.dart';
import 'raw_terminal_impl.dart';

/// One osewa session: its VT output feeds [terminal], input goes back as raw
/// bytes. Callbacks arrive on osewa threads through `NativeCallable.listener`.
final class RawSessionImpl implements RawSession, NativeCallbackTarget {
  RawSessionImpl({
    required OsewaLibrary lib,
    required Pointer<Void> handle,
    required Pointer<Void> ctx,
    required RawTerminalImpl terminal,
    required NativeCallable<Void Function(Pointer<Void>, Pointer<Uint8>, Size)>
        outputCallable,
    required NativeCallable<Void Function(Pointer<Void>, Int32, Pointer<Utf8>)>
        stateCallable,
    required NativeCallable<Void Function(Pointer<Void>, Pointer<Utf8>)>
        eventCallable,
  })  : _lib = lib,
        _handle = handle,
        _ctx = ctx,
        _terminal = terminal,
        _outputCallable = outputCallable,
        _stateCallable = stateCallable,
        _eventCallable = eventCallable;

  final OsewaLibrary _lib;
  final Pointer<Void> _handle;
  final Pointer<Void> _ctx;
  final RawTerminalImpl _terminal;
  final NativeCallable<Void Function(Pointer<Void>, Pointer<Uint8>, Size)>
      _outputCallable;
  final NativeCallable<Void Function(Pointer<Void>, Int32, Pointer<Utf8>)>
      _stateCallable;
  final NativeCallable<Void Function(Pointer<Void>, Pointer<Utf8>)>
      _eventCallable;

  final StreamController<LinkState> _states =
      StreamController<LinkState>.broadcast();
  LinkState _state = LinkState.connecting;
  bool _closed = false;
  final _sized = Completer<void>();

  @override
  Future<void> get sized => _sized.future;

  @override
  Stream<LinkState> get states => _states.stream;

  @override
  RawTerminal get terminal => _terminal;

  RawTerminalImpl get rawTerminal => _terminal;

  LinkState get state => _state;

  @override
  void onOutput(Uint8List bytes) {
    if (_closed) return;
    for (final piece in splitResizeRequests(bytes)) {
      switch (piece) {
        case OutputBytes(:final bytes):
          _terminal.write(bytes);
        case ResizeRequest(:final cols, :final rows):
          resize(cols, rows);
          if (!_sized.isCompleted) _sized.complete();
      }
    }
  }

  @override
  void onState(int state, String? detail) {
    if (_closed) return;
    final next = switch (state) {
      osewaConnected => LinkState.connected,
      osewaReconnecting => LinkState.reconnecting,
      osewaClosed => LinkState.closed,
      _ => LinkState.connecting,
    };
    _state = next;
    _states.add(next);
  }

  @override
  void onEvent(String json) {}

  @override
  void send(Uint8List bytes) {
    if (_closed || bytes.isEmpty) return;
    final buffer = malloc<Uint8>(bytes.length);
    try {
      buffer.asTypedList(bytes.length).setAll(0, bytes);
      final result = _lib.send(_handle, buffer, bytes.length);
      if (result == osewaErrFull) {
        // 1 MiB still outstanding: nothing was taken. The caller retries.
        return;
      }
      if (result != 0) {
        // Closed session: surface it as closed rather than silently dropping.
        onState(osewaClosed, 'send failed');
      }
    } finally {
      malloc.free(buffer);
    }
  }

  @override
  void paste(String text) {
    if (_closed) return;
    final ptr = text.toNativeUtf8(allocator: malloc);
    try {
      _lib.paste(_handle, ptr);
    } finally {
      malloc.free(ptr);
    }
  }

  @override
  void resize(int cols, int rows) {
    if (_closed) return;
    _terminal.resize(cols, rows);
    _lib.resize(_handle, cols, rows, 0, 0);
  }

  /// Repaint the whole screen into [terminal] after recreating a view.
  void redraw() {
    if (_closed) return;
    _lib.redraw(_handle);
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    if (!_sized.isCompleted) _sized.complete();
    unregisterTarget(_ctx);
    _lib.close(_handle);
    releaseBridge(_ctx);
    malloc.free(_ctx);
    _outputCallable.close();
    _stateCallable.close();
    _eventCallable.close();
    _terminal.dispose();
    _states.close();
  }

  @override
  void kill() {
    if (_closed) return;
    _closed = true;
    if (!_sized.isCompleted) _sized.complete();
    unregisterTarget(_ctx);
    _lib.kill(_handle);
    releaseBridge(_ctx);
    malloc.free(_ctx);
    _outputCallable.close();
    _stateCallable.close();
    _eventCallable.close();
    _terminal.dispose();
    _states.close();
  }
}

/// The JSON osewa hands the host so remote programs see the app's palette.
String appearanceJson() => jsonEncode(<String, Object>{
      'color_scheme': palette.terminalPalette.isDark ? 'dark' : 'light',
      'fg': _hex(palette.terminalForeground),
      'bg': _hex(palette.terminalBackground),
      'palette': <String>[
        for (var i = 0; i < 16; i++) _hex(palette.palette[i]),
      ],
    });

String _hex(int argb) =>
    '#${(argb & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';
