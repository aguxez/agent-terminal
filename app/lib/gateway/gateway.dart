/// The gateway client: one TCP connection to the phone's local forward, JSON
/// lines, Hello on every connect, and the reconnect loop the design describes.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../proto/json.dart';
import '../proto/messages.dart';

/// A line-framed connection to the gateway. Swappable so tests can talk to an
/// in-process server instead of a socket.
abstract interface class GatewayChannel {
  Stream<String> get lines;
  void send(String line);
  Future<void> close();
}

final class SocketChannel implements GatewayChannel {
  SocketChannel(this._socket) {
    _lines = _socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .asBroadcastStream();
  }

  static Future<SocketChannel> connect(String host, int port) async =>
      SocketChannel(await Socket.connect(host, port));

  final Socket _socket;
  late final Stream<String> _lines;

  @override
  Stream<String> get lines => _lines;

  @override
  void send(String line) => _socket.write(line);

  @override
  Future<void> close() async {
    await _socket.flush();
    await _socket.close();
    _socket.destroy();
  }
}

sealed class GatewayStatus {
  const GatewayStatus();
}

/// An attempt is in flight. [first] is true before the link was ever live.
final class Attempting extends GatewayStatus {
  const Attempting({required this.first});

  final bool first;
}

/// The host answered: a socket alone says nothing, since the phone's local
/// forward accepts one with no network behind it.
final class GatewayLive extends GatewayStatus {
  const GatewayLive();
}

/// Backoff after a failed attempt; [remaining] ticks down to the next try.
final class GatewayWaiting extends GatewayStatus {
  const GatewayWaiting({required this.attempt, required this.remaining});

  final int attempt;
  final Duration remaining;
}

final class GatewayClosed extends GatewayStatus {
  const GatewayClosed();
}

/// One gateway line as a message, or null when this build cannot read it: a
/// message nobody knows is not a reason to drop the link.
ServerMsg? decodeServerLine(String line) {
  if (line.trim().isEmpty) return null;
  try {
    return ServerMsg.fromJson(jsonObject(line));
  } on FormatException {
    return null;
  }
}

/// Reconnect delays, in order, the last repeating.
const gatewayBackoff = [
  Duration(seconds: 5),
  Duration(seconds: 10),
  Duration(seconds: 20),
  Duration(seconds: 30),
];

List<ClientMsg> _nothing() => const [];

final class GatewayClient {
  GatewayClient({
    required this.connect,
    required this.hello,
    this.resume = _nothing,
    this.backoff = gatewayBackoff,
    this.attemptTimeout = const Duration(seconds: 8),
  });

  /// Each call makes one fresh attempt: a new forward, then a new socket.
  final Future<GatewayChannel> Function() connect;

  /// Sent first on every connect; the host answers with a full Fleet.
  Hello hello;

  /// Sent after Hello on every connect: the host keeps per-connection state
  /// (watched panes) and forgets it when the connection ends.
  final List<ClientMsg> Function() resume;

  final List<Duration> backoff;

  /// How long the socket may take, and then the host's first line.
  final Duration attemptTimeout;

  final _messages = StreamController<ServerMsg>.broadcast();
  final _statuses = StreamController<GatewayStatus>.broadcast();

  GatewayChannel? _channel;
  StreamSubscription<String>? _lines;
  Timer? _countdown;
  Timer? _waitTimer;
  // Set while a socket is open and the host has not said anything on it.
  Timer? _unanswered;
  int _failures = 0;
  // Bumped by every attempt and every drop, so an attempt that was overtaken
  // (Retry now while connecting) closes its own socket instead of orphaning it.
  int _generation = 0;
  bool _everLive = false;
  bool _closed = false;
  Duration? _waiting;

  Stream<ServerMsg> get messages => _messages.stream;
  Stream<GatewayStatus> get statuses => _statuses.stream;

  /// The status as of now, for widgets that build before the first event.
  GatewayStatus get status {
    final waiting = _waiting;
    if (_closed) return const GatewayClosed();
    if (waiting != null) return GatewayWaiting(attempt: _failures, remaining: waiting);
    return Attempting(first: !_everLive);
  }

  void start() => _attempt();

  /// The user pressed Retry now: try at once, whatever the countdown says.
  void retryNow() {
    if (_closed) return;
    _stopWaiting();
    _dropChannel();
    _attempt();
  }

  /// False when there is no connection to write to: the message is dropped.
  bool send(ClientMsg msg) {
    final channel = _channel;
    if (channel == null || _unanswered != null) return false;
    channel.send(encodeLine(msg.toJson()));
    return true;
  }

  Future<void> dispose() async {
    _closed = true;
    _stopWaiting();
    _dropChannel();
    await _messages.close();
    await _statuses.close();
  }

  void _dropChannel() {
    _generation += 1;
    _unanswered?.cancel();
    _unanswered = null;
    _lines?.cancel();
    _lines = null;
    final channel = _channel;
    _channel = null;
    channel?.close();
  }

  Future<void> _attempt() async {
    if (_closed) return;
    _waiting = null;
    final generation = ++_generation;
    _statuses.add(Attempting(first: !_everLive));
    GatewayChannel channel;
    try {
      channel = await connect().timeout(attemptTimeout);
    } on Object {
      if (generation == _generation) _fail();
      return;
    }
    if (_closed || generation != _generation) {
      await channel.close();
      return;
    }
    _channel = channel;
    channel.send(encodeLine(hello.toJson()));
    for (final msg in resume()) {
      channel.send(encodeLine(msg.toJson()));
    }
    void lost() {
      if (generation == _generation) _fail();
    }

    _unanswered = Timer(attemptTimeout, lost);
    _lines = channel.lines.listen(
      _onLine,
      onError: (Object _) => lost(),
      onDone: lost,
      cancelOnError: true,
    );
  }

  void _onLine(String line) {
    final msg = decodeServerLine(line);
    if (msg == null) return;
    if (_unanswered != null) _answered();
    _messages.add(msg);
  }

  void _answered() {
    _unanswered?.cancel();
    _unanswered = null;
    _failures = 0;
    _everLive = true;
    _statuses.add(const GatewayLive());
  }

  void _stopWaiting() {
    _countdown?.cancel();
    _countdown = null;
    _waitTimer?.cancel();
    _waitTimer = null;
    _waiting = null;
  }

  void _fail() {
    if (_closed) return;
    _dropChannel();
    _failures += 1;
    final delay = backoff[_failures.clamp(1, backoff.length) - 1];
    _stopWaiting();
    _waiting = delay;
    _statuses.add(GatewayWaiting(attempt: _failures, remaining: delay));
    // The attempt is timed exactly; the ticker only drives the countdown label.
    _waitTimer = Timer(delay, () {
      _stopWaiting();
      _attempt();
    });
    _countdown = Timer.periodic(const Duration(seconds: 1), (_) {
      final left = _waiting;
      if (left == null) return;
      final next = left - const Duration(seconds: 1);
      _waiting = next > Duration.zero ? next : Duration.zero;
      _statuses.add(GatewayWaiting(attempt: _failures, remaining: _waiting!));
    });
  }
}
