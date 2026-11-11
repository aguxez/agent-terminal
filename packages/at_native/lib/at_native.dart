/// The app's view of the native layer: osewa (libosewa.so) and the raw
/// terminal (libghostty-vt.so). The app codes against these types only; the
/// FFI implementation lives under lib/src and is chosen by [AtNative.load].
library;

import 'dart:typed_data';

import 'package:flutter/widgets.dart';

enum LinkState { connecting, connected, reconnecting, closed }

/// An Ed25519 device key: PKCS#8 DER private bytes and the base64 raw public key.
final class DeviceKey {
  const DeviceKey({required this.pkcs8, required this.publicKey});
  final Uint8List pkcs8;
  final String publicKey;
}

final class LinkOptions {
  const LinkOptions({
    required this.addr,
    required this.serverKey,
    required this.deviceKey,
    required this.clientId,
    required this.deviceName,
  });

  /// osewa server, `ip:port`.
  final String addr;

  /// Base64 server key pinned at pairing.
  final String serverKey;
  final DeviceKey deviceKey;

  /// Stable per install.
  final String clientId;
  final String deviceName;
}

/// One osewa connection to a host; sessions and forwards share it.
abstract interface class OsewaLink {
  Stream<LinkState> get states;

  /// The latest state, for widgets that build before the first event.
  LinkState get state;

  /// A loopback port on the phone that reaches `host:port` on the server side
  /// (`localhost` is the server's loopback). Connections through it end when
  /// the link reconnects; open a new one then.
  Future<int> forward(String host, int port);

  /// Opens (or, with the same [tag], reuses) a terminal session running [argv].
  Future<RawSession> openSession({
    required List<String> argv,
    required String tag,
    required int cols,
    required int rows,
  });

  /// Tell osewa the network changed (connectivity callback), so it redials now.
  void networkChanged();
  void close();
}

/// A terminal session drawn by the app. Output feeds [terminal]; input is raw bytes.
abstract interface class RawSession {
  Stream<LinkState> get states;
  RawTerminal get terminal;
  void send(Uint8List bytes);
  void paste(String text);
  void resize(int cols, int rows);

  /// Detach; the session keeps running on the host.
  void close();
}

/// A libghostty-vt terminal. [changes] fires after output was applied.
abstract interface class RawTerminal implements Listenable {
  int get cols;
  int get rows;

  /// Plain text of the visible screen, for tests and accessibility.
  String visibleText();

  /// Encodes a key press for the running program (handles application cursor mode etc.).
  Uint8List encodeKey(RawKey key, {bool ctrl = false, bool alt = false, bool shift = false});
}

enum RawKey { enter, backspace, tab, escape, up, down, left, right, home, end, pageUp, pageDown, delete }

abstract interface class AtNative {
  /// Loads libosewa.so and libghostty-vt.so; throws [StateError] with the reason if either is missing.
  static AtNative load() => throw StateError('at_native: no implementation registered');

  DeviceKey generateKey();
  OsewaLink openLink(LinkOptions options);

  /// osewa's build string, e.g. for Settings.
  String buildInfo();

  /// The raw view: paints [terminal] in Geist Mono, scaled to fit the width.
  Widget terminalView(RawTerminal terminal, {Key? key});
}
