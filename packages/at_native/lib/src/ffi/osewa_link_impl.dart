import 'dart:async';
import 'dart:convert';
import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart';

import '../../at_native.dart';
import 'bridge.dart';
import 'ghostty_bindings.dart';
import 'native_registry.dart';
import 'osewa_bindings.dart';
import 'raw_session_impl.dart';
import 'raw_terminal_impl.dart';

/// One osewa link: the shared connection that raw sessions and forwards ride.
final class OsewaLinkImpl implements OsewaLink, NativeCallbackTarget {
  OsewaLinkImpl._({
    required OsewaLibrary osewa,
    required GhosttyLibrary ghostty,
    required Pointer<Void> handle,
    required Pointer<Void> ctx,
    required NativeCallable<Void Function(Pointer<Void>, Pointer<Uint8>, Size)>
        outputCallable,
    required NativeCallable<Void Function(Pointer<Void>, Int32, Pointer<Utf8>)>
        stateCallable,
    required NativeCallable<Void Function(Pointer<Void>, Uint32, Pointer<Utf8>)>
        statsCallable,
    required NativeCallable<Void Function(Pointer<Void>, Pointer<Utf8>)>
        eventCallable,
  })  : _osewa = osewa,
        _ghostty = ghostty,
        _handle = handle,
        _ctx = ctx,
        _outputCallable = outputCallable,
        _stateCallable = stateCallable,
        _statsCallable = statsCallable,
        _eventCallable = eventCallable;

  static OsewaLinkImpl open(
    OsewaLibrary osewa,
    GhosttyLibrary ghostty,
    LinkOptions options,
  ) {
    final outputCallable = NativeCallable<
        Void Function(Pointer<Void>, Pointer<Uint8>, Size)>.listener(
      _outputCallback,
    );
    final stateCallable = NativeCallable<
        Void Function(Pointer<Void>, Int32, Pointer<Utf8>)>.listener(
      _stateCallback,
    );
    final statsCallable = NativeCallable<
        Void Function(Pointer<Void>, Uint32, Pointer<Utf8>)>.listener(
      _statsCallback,
    );
    final eventCallable = NativeCallable<
        Void Function(Pointer<Void>, Pointer<Utf8>)>.listener(
      _eventCallback,
    );

    final opts = calloc<OsewaLinkOptions>();
    final addr = options.addr.toNativeUtf8(allocator: malloc);
    final serverKey = options.serverKey.toNativeUtf8(allocator: malloc);
    final clientId = options.clientId.toNativeUtf8(allocator: malloc);
    final deviceName = options.deviceName.toNativeUtf8(allocator: malloc);
    final deviceKey = malloc<Uint8>(options.deviceKey.pkcs8.length);
    final errOut = calloc<Pointer<Utf8>>();
    final callbacks = calloc<OsewaCallbacks>();
    // osewa hands `ctx` back on every callback; a token allocated up front is
    // the only value we can know before the handle exists.
    final ctx = malloc<Uint8>(1);
    try {
      deviceKey
          .asTypedList(options.deviceKey.pkcs8.length)
          .setAll(0, options.deviceKey.pkcs8);
      opts.ref
        ..addr = addr
        ..serverKey = serverKey
        ..quicPort = 0
        ..deviceKey = deviceKey
        ..deviceKeyLen = options.deviceKey.pkcs8.length
        ..clientId = clientId
        ..deviceName = deviceName;
      callbacks.ref
        ..ctx = ctx.cast()
        ..output = outputCallable.nativeFunction
        ..state = stateCallable.nativeFunction
        ..stats = statsCallable.nativeFunction
        ..event = eventCallable.nativeFunction;
      wireBridge(callbacks);

      final handle = osewa.linkOpen(opts, callbacks.ref, errOut);
      if (handle == nullptr) {
        final reason = _takeError(osewa, errOut.value);
        releaseBridge(ctx.cast());
        outputCallable.close();
        stateCallable.close();
        statsCallable.close();
        eventCallable.close();
        throw StateError('osewa_link_open failed: $reason');
      }
      final link = OsewaLinkImpl._(
        osewa: osewa,
        ghostty: ghostty,
        handle: handle,
        ctx: ctx.cast(),
        outputCallable: outputCallable,
        stateCallable: stateCallable,
        statsCallable: statsCallable,
        eventCallable: eventCallable,
      );
      registerTarget(ctx.cast(), link);
      return link;
    } finally {
      malloc.free(addr);
      malloc.free(serverKey);
      malloc.free(clientId);
      malloc.free(deviceName);
      malloc.free(deviceKey);
      calloc.free(errOut);
      calloc.free(callbacks);
      calloc.free(opts);
    }
  }

  final OsewaLibrary _osewa;
  final GhosttyLibrary _ghostty;
  final Pointer<Void> _handle;
  final Pointer<Void> _ctx;
  final NativeCallable<Void Function(Pointer<Void>, Pointer<Uint8>, Size)>
      _outputCallable;
  final NativeCallable<Void Function(Pointer<Void>, Int32, Pointer<Utf8>)>
      _stateCallable;
  final NativeCallable<Void Function(Pointer<Void>, Uint32, Pointer<Utf8>)>
      _statsCallable;
  final NativeCallable<Void Function(Pointer<Void>, Pointer<Utf8>)>
      _eventCallable;

  final StreamController<LinkState> _states =
      StreamController<LinkState>.broadcast();
  LinkState _state = LinkState.connecting;
  String? _carrier;
  bool _closed = false;

  @override
  Stream<LinkState> get states => _states.stream;

  @override
  LinkState get state => _state;

  String? get carrier => _carrier;

  @override
  void onOutput(Uint8List bytes) {}

  @override
  void onState(int state, String? detail) {
    if (_closed) return;
    final next = switch (state) {
      osewaConnected => LinkState.connected,
      osewaReconnecting => LinkState.reconnecting,
      osewaClosed => LinkState.closed,
      _ => LinkState.connecting,
    };
    if (next == LinkState.closed && detail != null) {
      debugPrint('at_native: link closed: $detail');
    }
    _state = next;
    _states.add(next);
  }

  @override
  void onEvent(String json) {}

  void onStats(int srttUs, String? carrier) {
    if (carrier != null) _carrier = carrier;
  }

  static void _outputCallback(Pointer<Void> ctx, Pointer<Uint8> bytes, int len) {
    try {
      final target = targetFor(ctx);
      if (target == null || len <= 0) return;
      target.onOutput(Uint8List.fromList(bytes.asTypedList(len)));
    } finally {
      if (bytes != nullptr) malloc.free(bytes);
    }
  }

  static void _stateCallback(Pointer<Void> ctx, int state, Pointer<Utf8> detail) {
    final text = takeString(detail);
    targetFor(ctx)?.onState(state, text);
  }

  static void _statsCallback(
    Pointer<Void> ctx,
    int srttUs,
    Pointer<Utf8> carrier,
  ) {
    final text = takeString(carrier);
    final target = targetFor(ctx);
    if (target is OsewaLinkImpl) target.onStats(srttUs, text);
  }

  static void _eventCallback(Pointer<Void> ctx, Pointer<Utf8> json) {
    final text = takeString(json);
    if (text != null) targetFor(ctx)?.onEvent(text);
  }

  @override
  Future<int> forward(String host, int port) async {
    if (_closed) throw StateError('link is closed');
    final hostPtr = host.toNativeUtf8(allocator: malloc);
    final errOut = calloc<Pointer<Utf8>>();
    try {
      final localPort =
          _osewa.linkForward(_handle, 0, hostPtr, port, errOut);
      if (localPort == 0) {
        throw StateError(
          'osewa_link_forward $host:$port failed: '
          '${_takeError(_osewa, errOut.value)}',
        );
      }
      return localPort;
    } finally {
      malloc.free(hostPtr);
      calloc.free(errOut);
    }
  }

  @override
  Future<RawSession> openSession({
    required List<String> argv,
    required String tag,
    required int cols,
    required int rows,
  }) async {
    if (_closed) throw StateError('link is closed');
    final outputCallable = NativeCallable<
        Void Function(Pointer<Void>, Pointer<Uint8>, Size)>.listener(
      _outputCallback,
    );
    final stateCallable = NativeCallable<
        Void Function(Pointer<Void>, Int32, Pointer<Utf8>)>.listener(
      _stateCallback,
    );
    final eventCallable = NativeCallable<
        Void Function(Pointer<Void>, Pointer<Utf8>)>.listener(
      _eventCallback,
    );

    final opts = calloc<OsewaOpenOptions>();
    final argvPtr = jsonEncode(argv).toNativeUtf8(allocator: malloc);
    final tagPtr = tag.toNativeUtf8(allocator: malloc);
    final appearance = appearanceJson().toNativeUtf8(allocator: malloc);
    final errOut = calloc<Pointer<Utf8>>();
    final callbacks = calloc<OsewaCallbacks>();
    final ctx = malloc<Uint8>(1);
    RawTerminalImpl? terminal;
    try {
      callbacks.ref
        ..ctx = ctx.cast()
        ..output = outputCallable.nativeFunction
        ..state = stateCallable.nativeFunction
        ..stats = nullptr
        ..event = eventCallable.nativeFunction;
      opts.ref
        ..addr = nullptr
        ..serverKey = nullptr
        ..quicPort = 0
        ..deviceKey = nullptr
        ..deviceKeyLen = 0
        ..clientId = nullptr
        ..deviceName = nullptr
        ..sessionId = nullptr
        ..argvJson = argvPtr
        ..cwd = nullptr
        ..cols = cols
        ..rows = rows
        ..widthPx = 0
        ..heightPx = 0
        ..predict = 1
        ..appearanceJson = appearance
        ..tag = tagPtr;
      wireBridge(callbacks);

      final handle = _osewa.openOn(_handle, opts, callbacks.ref, errOut);
      if (handle == nullptr) {
        final reason = _takeError(_osewa, errOut.value);
        releaseBridge(ctx.cast());
        outputCallable.close();
        stateCallable.close();
        eventCallable.close();
        malloc.free(ctx);
        throw StateError('osewa_open_on failed: $reason');
      }
      terminal = RawTerminalImpl(_ghostty, cols: cols, rows: rows);
      final session = RawSessionImpl(
        lib: _osewa,
        handle: handle,
        ctx: ctx.cast(),
        terminal: terminal,
        outputCallable: outputCallable,
        stateCallable: stateCallable,
        eventCallable: eventCallable,
      );
      registerTarget(ctx.cast(), session);
      return session;
    } catch (_) {
      terminal?.dispose();
      rethrow;
    } finally {
      malloc.free(argvPtr);
      malloc.free(tagPtr);
      malloc.free(appearance);
      calloc.free(errOut);
      calloc.free(callbacks);
      calloc.free(opts);
    }
  }

  @override
  void networkChanged() {
    if (_closed) return;
    _osewa.linkNetworkChanged(_handle);
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    unregisterTarget(_ctx);
    _osewa.linkClose(_handle);
    releaseBridge(_ctx);
    malloc.free(_ctx);
    _outputCallable.close();
    _stateCallable.close();
    _statsCallable.close();
    _eventCallable.close();
    _states.close();
  }

  static String _takeError(OsewaLibrary osewa, Pointer<Utf8> err) {
    if (err == nullptr) return 'unknown error';
    try {
      return err.toDartString();
    } finally {
      osewa.stringFree(err);
    }
  }
}
