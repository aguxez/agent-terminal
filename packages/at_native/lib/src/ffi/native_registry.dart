/// Routes osewa's C callbacks back to the Dart object that owns the handle.
///
/// Callbacks run on osewa threads and arrive through `NativeCallable.listener`,
/// so they are posted to this isolate. `ctx` is the native handle address,
/// which stays valid as an identity even after the handle is freed; a target
/// that closed ignores everything.
library;

import 'dart:ffi';
import 'dart:typed_data';

abstract interface class NativeCallbackTarget {
  void onOutput(Uint8List bytes);
  void onState(int state, String? detail);
  void onEvent(String json);
}

final Map<int, NativeCallbackTarget> _targets = <int, NativeCallbackTarget>{};

void registerTarget(Pointer<Void> handle, NativeCallbackTarget target) {
  _targets[handle.address] = target;
}

void unregisterTarget(Pointer<Void> handle) {
  _targets.remove(handle.address);
}

NativeCallbackTarget? targetFor(Pointer<Void> ctx) => _targets[ctx.address];
