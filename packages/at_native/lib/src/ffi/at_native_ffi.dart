import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/widgets.dart' show Key, ValueChanged, Widget;

import '../../at_native.dart';
import '../terminal/terminal_view.dart';
import 'ghostty_bindings.dart';
import 'native_library.dart';
import 'osewa_bindings.dart';
import 'osewa_link_impl.dart';
import 'raw_terminal_impl.dart';

/// The FFI implementation over libosewa and libghostty-vt
/// ([nativeLibraryFile] says where each platform finds them).
final class AtNativeFfi implements AtNative {
  AtNativeFfi._(this._osewa, this._ghostty, this._buildInfo);

  static final String _osewaLibrary = nativeLibraryFile('osewa');
  static final String _ghosttyLibrary = nativeLibraryFile('ghostty-vt');

  /// Opens [OsewaLibrary] and [GhosttyLibrary]; throws [StateError] naming the
  /// library that is missing or unloadable.
  static AtNative load() {
    final DynamicLibrary osewa;
    try {
      osewa = DynamicLibrary.open(_osewaLibrary);
    } on ArgumentError catch (error) {
      throw StateError('at_native: cannot load $_osewaLibrary: $error');
    }
    final DynamicLibrary ghostty;
    try {
      ghostty = DynamicLibrary.open(_ghosttyLibrary);
    } on ArgumentError catch (error) {
      throw StateError('at_native: cannot load $_ghosttyLibrary: $error');
    }
    final osewaLibrary = OsewaLibrary(osewa);
    final ghosttyLibrary = GhosttyLibrary(ghostty);
    return AtNativeFfi._(
      osewaLibrary,
      ghosttyLibrary,
      osewaLibrary.buildInfo().toDartString(),
    );
  }

  final OsewaLibrary _osewa;
  final GhosttyLibrary _ghostty;
  final String _buildInfo;

  @override
  DeviceKey generateKey() {
    const capacity = 256;
    final der = calloc<Uint8>(capacity);
    final length = calloc<Size>();
    try {
      final result = _osewa.generateKey(der, capacity, length);
      if (result != 0 || length.value == 0) {
        throw StateError('osewa_generate_key failed: $result');
      }
      final pkcs8 = Uint8List.fromList(der.asTypedList(length.value));
      final publicKeyPtr = _osewa.publicKey(der, length.value);
      if (publicKeyPtr == nullptr) {
        throw StateError('osewa_public_key failed');
      }
      try {
        return DeviceKey(pkcs8: pkcs8, publicKey: publicKeyPtr.toDartString());
      } finally {
        _osewa.stringFree(publicKeyPtr);
      }
    } finally {
      calloc.free(der);
      calloc.free(length);
    }
  }

  @override
  OsewaLink openLink(LinkOptions options) =>
      OsewaLinkImpl.open(_osewa, _ghostty, options);

  @override
  WritableRawTerminal createTerminal({required int cols, required int rows}) =>
      RawTerminalImpl(_ghostty, cols: cols, rows: rows);

  @override
  String buildInfo() => _buildInfo;

  @override
  Widget terminalView(
    RawTerminal terminal, {
    Key? key,
    ValueChanged<Uint8List>? onSend,
    TerminalZoom? zoom,
    void Function(int cols, int rows)? onResize,
  }) => TerminalView(
      key: key, terminal: terminal, onSend: onSend, zoom: zoom, onResize: onResize);
}
