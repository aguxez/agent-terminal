/// A stand-in for the native layer, for tests and for `--dart-define=AT_FAKE=1`
/// on a desk: a forward becomes a small TCP proxy, a session is a fake grid.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:at_native/at_native.dart';
import 'package:flutter/widgets.dart';

final class FakeAtNative implements AtNative {
  FakeAtNative({
    this.info = 'at_native · fake',
    this.connectDelay = const Duration(milliseconds: 40),
    this.forwardTarget,
    List<String>? rawText,
  }) : _rawText = rawText ??
            const [
              r'$ cargo build',
              '   Compiling redil v0.1.0',
              '    Finished `dev` profile in 1.42s',
              r'$ ',
            ];

  final String info;
  final Duration connectDelay;

  /// Where forwards go instead of the address they were given, for a desk.
  final (String, int)? forwardTarget;
  final List<String> _rawText;
  final Map<String, ServerSocket> _proxies = {};

  /// The link opened last, for a test to drop and to ask what woke it.
  FakeOsewaLink? link;

  @override
  String buildInfo() => info;

  @override
  DeviceKey generateKey() {
    final random = Random.secure();
    return DeviceKey(
      pkcs8: Uint8List.fromList(List<int>.generate(48, (_) => random.nextInt(256))),
      publicKey: 'ZmFrZS1kZXZpY2Uta2V5LTMyLWJ5dGVzISE=',
    );
  }

  @override
  OsewaLink openLink(LinkOptions options) =>
      link = FakeOsewaLink._(this, connectDelay, _rawText);

  @override
  WritableRawTerminal createTerminal({required int cols, required int rows}) =>
      FakeRawTerminal(cols: cols, rows: rows, text: const []);

  @override
  Widget terminalView(
    RawTerminal terminal, {
    Key? key,
    ValueChanged<Uint8List>? onSend,
    TerminalZoom? zoom,
    void Function(int cols, int rows)? onResize,
  }) =>
      FakeTerminalView(terminal: terminal, key: key);

  void dispose() {
    for (final proxy in _proxies.values) {
      proxy.close();
    }
    _proxies.clear();
  }

  /// What a forward does without osewa: listen on loopback and pipe to the
  /// target, which is what `osewa_link_forward` hands the app on a real phone.
  Future<int> _proxy(FakeOsewaLink link, String host, int port) async {
    final (targetHost, targetPort) = forwardTarget ?? (host, port);
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _proxies[host] = server;
    server.listen((client) async {
      // A closed link's forward still accepts, and hangs up with nothing behind it.
      if (link.state == LinkState.closed) {
        client.destroy();
        return;
      }
      Socket? target;
      try {
        target = await Socket.connect(
          targetHost == 'localhost' ? '127.0.0.1' : targetHost,
          targetPort,
        );
      } on Object {
        client.destroy();
        return;
      }
      final peer = target;
      // devbox probes new listeners and hangs up: a write after that fails
      // here, not in the test that is running.
      for (final socket in [client, peer]) {
        unawaited(socket.done.then((_) {}, onError: (Object _) {}));
      }
      client.listen(
        peer.add,
        onError: (Object _) => peer.destroy(),
        onDone: peer.destroy,
        cancelOnError: true,
      );
      peer.listen(
        client.add,
        onError: (Object _) => client.destroy(),
        onDone: client.destroy,
        cancelOnError: true,
      );
    });
    return server.port;
  }
}

final class FakeOsewaLink implements OsewaLink {
  FakeOsewaLink._(
    this._native,
    this._connectDelay,
    this._rawText,
  ) {
    _state = LinkState.connecting;
    Timer(_connectDelay, () {
      if (_closed) return;
      _state = LinkState.connected;
      _states.add(_state);
    });
  }

  final FakeAtNative _native;
  final Duration _connectDelay;
  final List<String> _rawText;
  final _states = StreamController<LinkState>.broadcast();
  LinkState _state = LinkState.connecting;
  bool _closed = false;
  final _sessions = <String, FakeRawSession>{};

  @override
  Stream<LinkState> get states => _states.stream;

  @override
  LinkState get state => _state;

  @override
  Future<int> forward(String host, int port) => _native._proxy(this, host, port);

  @override
  Future<RawSession> openSession({
    required List<String> argv,
    required String tag,
    required int cols,
    required int rows,
  }) async {
    final existing = _sessions[tag];
    if (existing != null) return existing;
    final session = FakeRawSession(cols: cols, rows: rows, text: _rawText, tag: tag);
    _sessions[tag] = session;
    return session;
  }

  int networkChanges = 0;

  void emit(LinkState next) {
    _state = next;
    _states.add(next);
  }

  @override
  void networkChanged() => networkChanges += 1;

  @override
  void close() {
    _closed = true;
    _state = LinkState.closed;
    _states.add(_state);
    _states.close();
  }
}

final class FakeRawSession implements RawSession {
  FakeRawSession({
    required int cols,
    required int rows,
    required List<String> text,
    required this.tag,
  }) : terminal = FakeRawTerminal(cols: cols, rows: rows, text: text);

  final String tag;
  final sent = <int>[];

  @override
  final FakeRawTerminal terminal;

  final _states = StreamController<LinkState>.broadcast();

  @override
  Stream<LinkState> get states => _states.stream;

  @override
  void send(Uint8List bytes) => sent.addAll(bytes);

  @override
  void paste(String text) => sent.addAll(text.codeUnits);

  @override
  void resize(int cols, int rows) {}

  @override
  Future<void> get sized => Future<void>.value();

  @override
  void kill() => close();

  @override
  void close() {
    if (!_states.isClosed) _states.close();
  }
}

final class FakeRawTerminal extends ChangeNotifier implements WritableRawTerminal {
  FakeRawTerminal({required this._cols, required this._rows, required List<String> text})
      : _buffer = StringBuffer(text.join('\n'));

  int _cols;
  int _rows;
  bool _disposed = false;
  final StringBuffer _buffer;

  @override
  int get cols => _cols;

  @override
  int get rows => _rows;

  /// The fake keeps no history; its text is whatever it was built with or written to.
  @override
  int get scrollbackRows => 0;

  @override
  int get totalRows => _rows;

  @override
  bool get mouseTracking => false;

  @override
  String visibleText() => _buffer.toString();

  @override
  void write(Uint8List bytes) {
    if (_disposed || bytes.isEmpty) return;
    _buffer.write(utf8.decode(bytes, allowMalformed: true));
    notifyListeners();
  }

  @override
  void resize(int cols, int rows) {
    if (_disposed || (cols == _cols && rows == _rows)) return;
    _cols = cols;
    _rows = rows;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  @override
  Uint8List encodeKey(RawKey key, {bool ctrl = false, bool alt = false, bool shift = false}) {
    final bytes = switch (key) {
      RawKey.enter => [13],
      RawKey.tab => [9],
      RawKey.escape => [27],
      RawKey.backspace => [127],
      RawKey.up => [27, 91, 65],
      RawKey.down => [27, 91, 66],
      RawKey.right => [27, 91, 67],
      RawKey.left => [27, 91, 68],
      RawKey.home => [27, 91, 72],
      RawKey.end => [27, 91, 70],
      RawKey.delete => [27, 91, 51, 126],
      RawKey.pageUp => [27, 91, 53, 126],
      RawKey.pageDown => [27, 91, 54, 126],
    };
    if (ctrl && bytes.length == 1) {
      final c = bytes.first;
      if (c >= 0x40 && c <= 0x7f) return Uint8List.fromList([c & 0x1f]);
    }
    return Uint8List.fromList(bytes);
  }
}

/// The raw view in the fake: the grid as mono text, until libghostty-vt paints it.
class FakeTerminalView extends StatelessWidget {
  const FakeTerminalView({required this.terminal, super.key});

  final RawTerminal terminal;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: terminal,
        builder: (context, _) => SingleChildScrollView(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Text(
            terminal.visibleText(),
            style: TextStyle(
              fontFamily: 'GeistMono',
              fontSize: 11.5,
              height: 1.5,
              letterSpacing: 0,
              color: Color(terminalPalette.foreground),
            ),
          ),
        ),
      );
}
