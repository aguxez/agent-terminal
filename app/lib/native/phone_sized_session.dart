import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:at_native/at_native.dart';

/// A mirror that holds the remote pane size only while this Raw view is open.
final class PhoneSizedSession implements RawSession {
  PhoneSizedSession(this._session) {
    _keepalive = Timer.periodic(
      const Duration(seconds: 3),
      (_) => _write(const {'type': 'keep'}),
    );
  }

  final RawSession _session;
  late final Timer _keepalive;
  bool _closed = false;

  @override
  RawTerminal get terminal => _session.terminal;

  @override
  Stream<LinkState> get states => _session.states;

  @override
  Future<void> get sized => _session.sized;

  void _write(Map<String, Object> command) {
    if (_closed) return;
    _session.send(Uint8List.fromList(utf8.encode('${jsonEncode(command)}\n')));
  }

  @override
  void send(Uint8List bytes) => _write({'type': 'input', 'bytes': base64Encode(bytes)});

  @override
  void paste(String text) => send(Uint8List.fromList(utf8.encode(text)));

  @override
  void resize(int cols, int rows) => _write({'type': 'resize', 'cols': cols, 'rows': rows});

  @override
  void close() => kill();

  @override
  void kill() {
    if (_closed) return;
    _write(const {'type': 'release'});
    _closed = true;
    _keepalive.cancel();
    _session.kill();
  }
}
