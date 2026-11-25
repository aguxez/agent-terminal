/// libat_bridge: osewa lends callback buffers only for the call, and a
/// `NativeCallable.listener` runs later, so the bridge copies them first.
/// The listener frees each copy (libc `free`, which `malloc.free` is).
library;

import 'dart:ffi';

import 'package:ffi/ffi.dart';

import 'native_library.dart';
import 'osewa_bindings.dart';

final class _Bridge {
  _Bridge(DynamicLibrary lib)
      : output = lib.lookup('at_bridge_output'),
        state = lib.lookup('at_bridge_state'),
        stats = lib.lookup('at_bridge_stats'),
        event = lib.lookup('at_bridge_event');

  final Pointer<NativeFunction<Void Function(Pointer<Void>, Pointer<Uint8>, Size)>> output;
  final Pointer<NativeFunction<Void Function(Pointer<Void>, Int32, Pointer<Utf8>)>> state;
  final Pointer<NativeFunction<Void Function(Pointer<Void>, Uint32, Pointer<Utf8>)>> stats;
  final Pointer<NativeFunction<Void Function(Pointer<Void>, Pointer<Utf8>)>> event;
}

final _Bridge _bridge = _Bridge(openNativeLibrary('at_bridge'));
final Map<int, Pointer<OsewaCallbacks>> _inner = <int, Pointer<OsewaCallbacks>>{};

/// Rewrites [callbacks] (already filled with the Dart listeners and their ctx)
/// to go through the copying trampolines. The listeners' table stays alive
/// until [releaseBridge] with the same ctx, after the osewa handle is closed.
void wireBridge(Pointer<OsewaCallbacks> callbacks) {
  final inner = malloc<OsewaCallbacks>();
  final ctx = callbacks.ref.ctx;
  inner.ref
    ..ctx = ctx
    ..output = callbacks.ref.output
    ..state = callbacks.ref.state
    ..stats = callbacks.ref.stats
    ..event = callbacks.ref.event;
  _inner[ctx.address] = inner;
  callbacks.ref
    ..ctx = inner.cast()
    ..output = _bridge.output
    ..state = _bridge.state
    ..stats = callbacks.ref.stats == nullptr ? nullptr : _bridge.stats
    ..event = _bridge.event;
}

void releaseBridge(Pointer<Void> ctx) {
  final inner = _inner.remove(ctx.address);
  if (inner != null) malloc.free(inner);
}

String? takeString(Pointer<Utf8> s) {
  if (s == nullptr) return null;
  try {
    return s.toDartString();
  } finally {
    malloc.free(s);
  }
}
