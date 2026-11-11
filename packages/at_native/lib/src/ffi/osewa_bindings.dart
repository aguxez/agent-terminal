/// dart:ffi binding for the subset of `osewa.h` (osewa v0.1.2) the app uses.
///
/// Structs follow the C layout in that header; do not reorder fields.
library;

import 'dart:ffi';

import 'package:ffi/ffi.dart';

final class OsewaCallbacks extends Struct {
  external Pointer<Void> ctx;
  external Pointer<NativeFunction<Void Function(Pointer<Void>, Pointer<Uint8>, Size)>>
      output;
  external Pointer<NativeFunction<Void Function(Pointer<Void>, Int32, Pointer<Utf8>)>>
      state;
  external Pointer<NativeFunction<Void Function(Pointer<Void>, Uint32, Pointer<Utf8>)>>
      stats;
  external Pointer<NativeFunction<Void Function(Pointer<Void>, Pointer<Utf8>)>>
      event;
}

final class OsewaOpenOptions extends Struct {
  external Pointer<Utf8> addr;
  external Pointer<Utf8> serverKey;
  @Uint16()
  external int quicPort;
  external Pointer<Uint8> deviceKey;
  @Size()
  external int deviceKeyLen;
  external Pointer<Utf8> clientId;
  external Pointer<Utf8> deviceName;
  external Pointer<Utf8> sessionId;
  external Pointer<Utf8> argvJson;
  external Pointer<Utf8> cwd;
  @Uint16()
  external int cols;
  @Uint16()
  external int rows;
  @Uint32()
  external int widthPx;
  @Uint32()
  external int heightPx;
  @Int32()
  external int predict;
  external Pointer<Utf8> appearanceJson;
  external Pointer<Utf8> tag;
}

final class OsewaLinkOptions extends Struct {
  external Pointer<Utf8> addr;
  external Pointer<Utf8> serverKey;
  @Uint16()
  external int quicPort;
  external Pointer<Uint8> deviceKey;
  @Size()
  external int deviceKeyLen;
  external Pointer<Utf8> clientId;
  external Pointer<Utf8> deviceName;
}

const int osewaErr = -1;
const int osewaErrFull = -2;
const int osewaConnecting = 0;
const int osewaConnected = 1;
const int osewaReconnecting = 2;
const int osewaClosed = 3;

class OsewaLibrary {
  OsewaLibrary(DynamicLibrary lib)
      : linkOpen = lib.lookupFunction<
            Pointer<Void> Function(
                Pointer<OsewaLinkOptions>, OsewaCallbacks, Pointer<Pointer<Utf8>>),
            Pointer<Void> Function(Pointer<OsewaLinkOptions>, OsewaCallbacks,
                Pointer<Pointer<Utf8>>)>('osewa_link_open'),
        openOn = lib.lookupFunction<
            Pointer<Void> Function(Pointer<Void>, Pointer<OsewaOpenOptions>,
                OsewaCallbacks, Pointer<Pointer<Utf8>>),
            Pointer<Void> Function(Pointer<Void>, Pointer<OsewaOpenOptions>,
                OsewaCallbacks, Pointer<Pointer<Utf8>>)>('osewa_open_on'),
        linkForward = lib.lookupFunction<
            Uint16 Function(
                Pointer<Void>, Uint16, Pointer<Utf8>, Uint16, Pointer<Pointer<Utf8>>),
            int Function(Pointer<Void>, int, Pointer<Utf8>, int,
                Pointer<Pointer<Utf8>>)>('osewa_link_forward'),
        linkClose = lib.lookupFunction<Void Function(Pointer<Void>),
            void Function(Pointer<Void>)>('osewa_link_close'),
        linkNetworkChanged = lib.lookupFunction<Void Function(Pointer<Void>),
            void Function(Pointer<Void>)>('osewa_link_network_changed'),
        send = lib.lookupFunction<
                Int32 Function(Pointer<Void>, Pointer<Uint8>, Size),
                int Function(Pointer<Void>, Pointer<Uint8>, int)>('osewa_send'),
        paste = lib.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Utf8>),
            int Function(Pointer<Void>, Pointer<Utf8>)>('osewa_paste'),
        resize = lib.lookupFunction<
            Void Function(Pointer<Void>, Uint16, Uint16, Uint32, Uint32),
            void Function(
                Pointer<Void>, int, int, int, int)>('osewa_resize'),
        redraw = lib.lookupFunction<Void Function(Pointer<Void>),
            void Function(Pointer<Void>)>('osewa_redraw'),
        networkChanged = lib.lookupFunction<Void Function(Pointer<Void>),
            void Function(Pointer<Void>)>('osewa_network_changed'),
        close = lib.lookupFunction<Void Function(Pointer<Void>),
            void Function(Pointer<Void>)>('osewa_close'),
        kill = lib.lookupFunction<Void Function(Pointer<Void>),
            void Function(Pointer<Void>)>('osewa_kill'),
        generateKey = lib.lookupFunction<
            Int32 Function(Pointer<Uint8>, Size, Pointer<Size>),
            int Function(Pointer<Uint8>, int, Pointer<Size>)>('osewa_generate_key'),
        publicKey = lib.lookupFunction<
                Pointer<Utf8> Function(Pointer<Uint8>, Size),
                Pointer<Utf8> Function(Pointer<Uint8>, int)>(
            'osewa_public_key'),
        buildInfo = lib.lookupFunction<Pointer<Utf8> Function(),
            Pointer<Utf8> Function()>('osewa_build_info'),
        stringFree = lib.lookupFunction<Void Function(Pointer<Utf8>),
            void Function(Pointer<Utf8>)>('osewa_string_free');

  final Pointer<Void> Function(
      Pointer<OsewaLinkOptions>, OsewaCallbacks, Pointer<Pointer<Utf8>>) linkOpen;
  final Pointer<Void> Function(Pointer<Void>, Pointer<OsewaOpenOptions>,
      OsewaCallbacks, Pointer<Pointer<Utf8>>) openOn;
  final int Function(
      Pointer<Void>, int, Pointer<Utf8>, int, Pointer<Pointer<Utf8>>) linkForward;
  final void Function(Pointer<Void>) linkClose;
  final void Function(Pointer<Void>) linkNetworkChanged;
  final int Function(Pointer<Void>, Pointer<Uint8>, int) send;
  final int Function(Pointer<Void>, Pointer<Utf8>) paste;
  final void Function(Pointer<Void>, int, int, int, int) resize;
  final void Function(Pointer<Void>) redraw;
  final void Function(Pointer<Void>) networkChanged;
  final void Function(Pointer<Void>) close;
  final void Function(Pointer<Void>) kill;
  final int Function(Pointer<Uint8>, int, Pointer<Size>) generateKey;
  final Pointer<Utf8> Function(Pointer<Uint8>, int) publicKey;
  final Pointer<Utf8> Function() buildInfo;
  final void Function(Pointer<Utf8>) stringFree;
}
