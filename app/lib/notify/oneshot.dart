/// A short conversation with one paired host, from an isolate that has no
/// gateway of its own: the shade's answer and a registration for a host the
/// app is not connected to both open a link, say Hello, speak, and hang up.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_native/at_native.dart';

import '../gateway/gateway.dart';
import '../pairing/saved_pairing.dart';
import '../proto/json.dart';
import '../proto/messages.dart';

/// How long osewa may take to come up in a cold background isolate.
const linkPatience = Duration(seconds: 8);

/// Seconds the host may take to say one thing before it is taken as silent.
const hostPatience = Duration(seconds: 6);

final class OneShot {
  OneShot._(this._link, this._socket, this._lines, this.patience, this.linkTime);

  final OsewaLink _link;
  final Socket _socket;
  final StreamIterator<ServerMsg?> _lines;
  final Duration patience;

  /// How long the link took to come up.
  final Duration linkTime;

  /// Opens the link, the forward and the socket to [pairing]'s gateway and says
  /// Hello for [session] (null asks for the host's own). Throws when any of
  /// them does not come up in [linkTimeout]; the link is closed then.
  static Future<OneShot> open({
    required SavedPairing pairing,
    required AtNative native,
    String? session,
    Duration patience = hostPatience,
    Duration linkTimeout = linkPatience,
  }) async {
    final clock = Stopwatch()..start();
    final link = native.openLink(LinkOptions(
      addr: pairing.addr,
      serverKey: pairing.serverKey,
      deviceKey: DeviceKey(pkcs8: pairing.deviceKeyPkcs8, publicKey: pairing.devicePublicKey),
      clientId: pairing.clientId,
      deviceName: pairing.deviceName,
    ));
    Socket? socket;
    try {
      if (link.state != LinkState.connected) {
        await link.states.firstWhere((state) => state == LinkState.connected).timeout(linkTimeout);
      }
      final linkTime = clock.elapsed;
      final port = await link.forward('localhost', pairing.gatewayPort);
      socket = await Socket.connect('127.0.0.1', port).timeout(linkTimeout);
      socket.setOption(SocketOption.tcpNoDelay, true);
      final lines = StreamIterator<ServerMsg?>(socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .map(decodeServerLine));
      final conversation = OneShot._(link, socket, lines, patience, linkTime);
      conversation.send(Hello(proto: 1, client: 'phone', session: session));
      await socket.flush();
      return conversation;
    } on Object {
      await socket?.close();
      link.close();
      rethrow;
    }
  }

  /// The next message, or null when the host says nothing more in [patience].
  Future<ServerMsg?> next() async {
    try {
      return await _lines.moveNext().timeout(patience) ? _lines.current : null;
    } on TimeoutException {
      return null;
    }
  }

  void send(ClientMsg msg) => _socket.write(encodeLine(msg.toJson()));

  Future<void> flush() => _socket.flush();

  Future<void> close() async {
    await _lines.cancel();
    await _socket.close();
    _link.close();
  }
}
