/// Post-quantum SSH transport implementing [OsewaLink] as an alternative to
/// osewa for reaching a Redil host (`redil serve` + `redil mirror`).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:at_native/at_native.dart';
import 'package:dartssh2/dartssh2.dart';

import 'ssh_key.dart';
import 'ssh_policy.dart';

/// Redials made at once after a drop or a failed connect.
const sshAggressiveBackoff = [
  Duration.zero,
  Duration(milliseconds: 500),
  Duration(seconds: 1),
];

/// Reconnect delays once those are spent, the last repeating.
const sshReconnectBackoff = [
  Duration(seconds: 2),
  Duration(seconds: 5),
  Duration(seconds: 10),
  Duration(seconds: 20),
  Duration(seconds: 30),
];

/// How often a connected link asks the host to answer, and how long it waits.
const sshKeepAliveInterval = Duration(seconds: 15);

final class SshLinkOptions {
  const SshLinkOptions({
    required this.sshHost,
    this.sshPort = 22,
    required this.sshUser,
    required this.privateKeyPem,
    required this.hostKeyFingerprint,
    this.hostKeyType,
    this.kexPolicy = SshKexPolicy.postQuantumOnly,
    this.connectTimeout = const Duration(seconds: 10),
    this.keepAliveInterval = sshKeepAliveInterval,
    this.backoff = sshReconnectBackoff,
    this.aggressiveBackoff = sshAggressiveBackoff,
  });

  final String sshHost;
  final int sshPort;
  final String sshUser;

  /// OpenSSH PEM private key stored in secure storage.
  final String privateKeyPem;

  /// Pinned server host-key SHA-256 fingerprint (`SHA256:...`).
  final String hostKeyFingerprint;

  /// Optional pinned server host-key algorithm (e.g. `ssh-ed25519`).
  final String? hostKeyType;
  final SshKexPolicy kexPolicy;
  final Duration connectTimeout;

  /// Also how long a reply may take before the connection counts as dead.
  final Duration keepAliveInterval;
  final List<Duration> backoff;
  final List<Duration> aggressiveBackoff;
}

/// One persistent post-quantum SSH connection to a Redil host.
///
/// Implements [OsewaLink] so [AppController], [GatewayClient], voice and raw
/// terminal views run unchanged over SSH without osewa running alongside it.
final class SshLink implements OsewaLink {
  SshLink({
    required this.options,
    required this.native,
  }) : _identities = SSHKeyPair.fromPem(options.privateKeyPem) {
    unawaited(_connectLoop());
  }

  final SshLinkOptions options;
  final AtNative native;
  final List<SSHKeyPair> _identities;

  final _states = StreamController<LinkState>.broadcast();
  LinkState _state = LinkState.connecting;
  SSHClient? _client;
  Completer<SSHClient>? _ready = Completer<SSHClient>();
  SSHSocket? _socket;
  Timer? _retryTimer;
  Timer? _probeTimer;
  bool _probing = false;
  // Bumped on every trip to the background or back: a wait that spans one says
  // nothing, since the system may have held the app and not the network.
  int _wakes = 0;
  int _failures = 0;
  int _generation = 0;
  bool _connecting = false;
  bool _closed = false;
  bool _backgrounded = false;

  final List<_LocalForward> _forwards = [];
  final Set<_SshRawSession> _sessions = {};

  @override
  Stream<LinkState> get states => _states.stream;

  @override
  LinkState get state => _state;

  void _setState(LinkState next) {
    if (_state == next || _closed && next != LinkState.closed) return;
    _state = next;
    if (!_states.isClosed) _states.add(next);
  }

  Future<SSHClient> _waitForClient() async {
    if (_closed) throw StateError('SshLink is closed');
    final current = _client;
    if (current != null && !current.isClosed) return current;
    final ready = _ready ??= Completer<SSHClient>();
    return ready.future;
  }

  Future<void> _connectLoop() async {
    if (_closed) return;
    final generation = ++_generation;
    _connecting = true;
    _setState(_failures == 0 ? LinkState.connecting : LinkState.reconnecting);
    SSHClient? client;
    SSHSocket? dialled;
    try {
      final socket = await SSHSocket.connect(
        options.sshHost,
        options.sshPort,
        timeout: options.connectTimeout,
      );
      if (_closed || generation != _generation) {
        await socket.close();
        return;
      }
      dialled = socket;
      client = SSHClient(
        socket,
        username: options.sshUser,
        identities: _identities,
        algorithms: sshAlgorithmsFor(options.kexPolicy),
        // dartssh2 never drops a link over a missing reply, and one missing
        // reply stops its keepalives: [_probe] asks instead.
        keepAliveInterval: null,
        onVerifyHostKey: (type, fingerprint) {
          final verdict = verifyPinnedHostKey(
            pinnedFingerprint: options.hostKeyFingerprint,
            pinnedKeyType: options.hostKeyType,
            actualKeyType: type,
            actualFingerprint: formatHostKeyFingerprint(fingerprint),
          );
          return verdict is HostKeyMatched;
        },
      );
      await client.authenticated.timeout(options.connectTimeout);
    } on Object {
      client?.close();
      if (_closed || generation != _generation) return;
      _connecting = false;
      _scheduleReconnect();
      return;
    }

    if (_closed || generation != _generation) {
      client.close();
      return;
    }

    _connecting = false;
    _client = client;
    _socket = dialled;
    _failures = 0;
    _setState(LinkState.connected);
    final ready = _ready;
    if (ready != null && !ready.isCompleted) {
      ready.complete(client);
    }

    final active = client;
    _probeTimer?.cancel();
    _probing = false;
    _probeTimer = Timer.periodic(options.keepAliveInterval, (_) => unawaited(_probe(active)));
    unawaited(active.done.then((_) => _lost(active), onError: (Object _) => _lost(active)));
  }

  /// A connection can die with neither end told (sleep, a new network, a NAT
  /// that forgot it), and then reads as open for as long as TCP retries.
  Future<void> _probe(SSHClient client) async {
    if (_probing || !identical(_client, client)) return;
    _probing = true;
    final wakes = _wakes;
    try {
      await client.ping().timeout(options.keepAliveInterval);
    } on TimeoutException {
      if (!_backgrounded && wakes == _wakes) _lost(client);
    } on Object {
      // A closed client is [done]'s to report.
    }
    if (identical(_client, client)) _probing = false;
  }

  void _lost(SSHClient client) {
    if (_closed || !identical(_client, client)) return;
    final socket = _socket;
    _forget();
    client.close();
    // A close waits on a peer that may never answer.
    socket?.destroy();
    _scheduleReconnect();
  }

  void _forget() {
    _probeTimer?.cancel();
    _probeTimer = null;
    _probing = false;
    _client = null;
    _socket = null;
    if (_ready?.isCompleted ?? true) _ready = Completer<SSHClient>();
  }

  void _scheduleReconnect() {
    if (_closed) return;
    _setState(LinkState.reconnecting);
    _retryTimer?.cancel();
    _retryTimer = null;
    if (_backgrounded) return;
    _failures += 1;
    final aggressive = options.aggressiveBackoff;
    final delay = _failures <= aggressive.length
        ? aggressive[_failures - 1]
        : options.backoff[(_failures - aggressive.length).clamp(1, options.backoff.length) - 1];
    _retryTimer = Timer(delay, () {
      if (!_closed) unawaited(_connectLoop());
    });
  }

  /// Behind, a connected client is left alone and a lost one is not redialled.
  /// Back in front, a link waiting to redial does so at once; a connect in
  /// flight is left to finish. Unlike [networkChanged] this never tears a
  /// healthy client down.
  void setBackgrounded(bool value) {
    if (_closed) return;
    if (_backgrounded != value) _wakes += 1;
    _backgrounded = value;
    final client = _client;
    final connected = client != null && !client.isClosed;
    if (!value && connected) {
      unawaited(_probe(client));
      return;
    }
    _retryTimer?.cancel();
    _retryTimer = null;
    if (!value) {
      _failures = 0;
      if (!_connecting) unawaited(_connectLoop());
    }
  }

  @override
  Future<int> forward(String host, int port) async {
    if (_closed) throw StateError('SshLink is closed');
    final targetHost = host == 'localhost' ? '127.0.0.1' : host;
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final forward = _LocalForward(
      server: server,
      targetHost: targetHost,
      targetPort: port,
      getClient: _waitForClient,
    );
    _forwards.add(forward);
    return server.port;
  }

  @override
  Future<RawSession> openSession({
    required List<String> argv,
    required String tag,
    required int cols,
    required int rows,
  }) async {
    final client = await _waitForClient();
    final command = shellQuoteArgv(argv);
    final sshSession = await client.execute(
      command,
      pty: SSHPtyConfig(type: 'xterm-256color', width: cols, height: rows),
    );
    final terminal = native.createTerminal(cols: cols, rows: rows);
    final session = _SshRawSession(
      sshSession: sshSession,
      terminal: terminal,
      onClosed: (s) => _sessions.remove(s),
    );
    _sessions.add(session);
    return session;
  }

  @override
  void networkChanged() {
    if (_closed) return;
    _retryTimer?.cancel();
    _retryTimer = null;
    final old = _client;
    _forget();
    old?.close();
    _failures = 0;
    unawaited(_connectLoop());
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _generation += 1;
    _retryTimer?.cancel();
    _retryTimer = null;
    final ready = _ready;
    if (ready != null && !ready.isCompleted) {
      // Nobody may be waiting for the client: the error is only for those who are.
      ready.future.ignore();
      ready.completeError(StateError('SshLink closed'));
    }
    for (final forward in List<_LocalForward>.of(_forwards)) {
      forward.close();
    }
    _forwards.clear();
    for (final session in List<_SshRawSession>.of(_sessions)) {
      session.close();
    }
    _sessions.clear();
    _probeTimer?.cancel();
    _probeTimer = null;
    _client?.close();
    _client = null;
    _socket = null;
    _setState(LinkState.closed);
    if (!_states.isClosed) _states.close();
  }
}

final class _LocalForward {
  _LocalForward({
    required this.server,
    required this.targetHost,
    required this.targetPort,
    required this.getClient,
  }) {
    _sub = server.listen(_accept, onError: (Object _) {});
  }

  final ServerSocket server;
  final String targetHost;
  final int targetPort;
  final Future<SSHClient> Function() getClient;
  late final StreamSubscription<Socket> _sub;
  final Set<Socket> _sockets = {};
  bool _closed = false;

  Future<void> _accept(Socket local) async {
    if (_closed) {
      local.destroy();
      return;
    }
    _sockets.add(local);
    unawaited(local.done.then((_) => _sockets.remove(local), onError: (Object _) {
      _sockets.remove(local);
    }));

    SSHForwardChannel channel;
    try {
      final client = await getClient();
      channel = await client.forwardLocal(targetHost, targetPort);
    } on Object {
      local.destroy();
      return;
    }

    if (_closed) {
      channel.close();
      local.destroy();
      return;
    }

    final localSub = local.listen(
      (data) => channel.sink.add(Uint8List.fromList(data)),
      onError: (Object _) => channel.close(),
      onDone: channel.close,
      cancelOnError: true,
    );
    final remoteSub = channel.stream.listen(
      local.add,
      onError: (Object _) => local.destroy(),
      onDone: () {
        unawaited(local.close().catchError((Object _) {}));
      },
      cancelOnError: true,
    );
    unawaited(channel.done.whenComplete(() {
      unawaited(localSub.cancel());
      unawaited(remoteSub.cancel());
      local.destroy();
    }));
  }

  void close() {
    if (_closed) return;
    _closed = true;
    unawaited(_sub.cancel());
    for (final socket in List<Socket>.of(_sockets)) {
      socket.destroy();
    }
    _sockets.clear();
    unawaited(server.close());
  }
}

final class _SshRawSession implements RawSession {
  _SshRawSession({
    required this._sshSession,
    required this._terminal,
    required this.onClosed,
  }) {
    _stdoutSub = _sshSession.stdout.listen(
      _terminal.write,
      onError: (Object _) => _finish(),
      onDone: _finish,
    );
    _stderrSub = _sshSession.stderr.listen(
      _terminal.write,
      onError: (Object _) {},
    );
    unawaited(_sshSession.done.whenComplete(_finish));
    _states.add(LinkState.connected);
    _sized.complete();
  }

  final SSHSession _sshSession;
  final WritableRawTerminal _terminal;
  final void Function(_SshRawSession) onClosed;

  final _states = StreamController<LinkState>.broadcast();
  final _sized = Completer<void>();
  late final StreamSubscription<Uint8List> _stdoutSub;
  late final StreamSubscription<Uint8List> _stderrSub;
  bool _closed = false;

  @override
  Stream<LinkState> get states => _states.stream;

  @override
  RawTerminal get terminal => _terminal;

  @override
  Future<void> get sized => _sized.future;

  @override
  void send(Uint8List bytes) {
    if (_closed || bytes.isEmpty) return;
    _sshSession.write(bytes);
  }

  @override
  void paste(String text) {
    if (_closed || text.isEmpty) return;
    _sshSession.write(Uint8List.fromList(utf8.encode(text)));
  }

  @override
  void resize(int cols, int rows) {
    if (_closed) return;
    _terminal.resize(cols, rows);
    _sshSession.resizeTerminal(cols, rows);
  }

  @override
  void kill() {
    if (!_closed) {
      try {
        _sshSession.kill(SSHSignal.TERM);
      } on Object {
        // Channel may already be closing.
      }
    }
    close();
  }

  @override
  void close() {
    if (_closed) return;
    _sshSession.close();
    _finish();
  }

  void _finish() {
    if (_closed) return;
    _closed = true;
    unawaited(_stdoutSub.cancel());
    unawaited(_stderrSub.cancel());
    if (!_sized.isCompleted) _sized.complete();
    if (!_states.isClosed) {
      _states.add(LinkState.closed);
      _states.close();
    }
    _terminal.dispose();
    onClosed(this);
  }
}

/// Outcome of probing an SSH host during onboarding or verification.
sealed class SshProbeOutcome {
  const SshProbeOutcome();
}

final class SshProbeReady extends SshProbeOutcome {
  const SshProbeReady({required this.keyType, required this.fingerprint});

  final String keyType;
  final String fingerprint;
}

final class SshProbeHostKeyUnknown extends SshProbeOutcome {
  const SshProbeHostKeyUnknown({required this.keyType, required this.fingerprint});

  final String keyType;
  final String fingerprint;
}

final class SshProbeHostKeyChanged extends SshProbeOutcome {
  const SshProbeHostKeyChanged({
    required this.expectedFingerprint,
    required this.actualFingerprint,
    required this.keyType,
  });

  final String expectedFingerprint;
  final String actualFingerprint;
  final String keyType;
}

final class SshProbePostQuantumUnsupported extends SshProbeOutcome {
  const SshProbePostQuantumUnsupported(this.reason);

  final String reason;
}

final class SshProbeAuthFailed extends SshProbeOutcome {
  const SshProbeAuthFailed(this.reason);

  final String reason;
}

final class SshProbeUnreachable extends SshProbeOutcome {
  const SshProbeUnreachable(this.reason);

  final String reason;
}

/// Connects to an SSH host to verify post-quantum KEX, host-key pinning, and
/// public-key authentication without starting a persistent link.
Future<SshProbeOutcome> probeSshHost({
  required String sshHost,
  int sshPort = 22,
  required String sshUser,
  required String privateKeyPem,
  String? pinnedFingerprint,
  String? pinnedKeyType,
  SshKexPolicy kexPolicy = SshKexPolicy.postQuantumOnly,
  Duration timeout = const Duration(seconds: 10),
}) async {
  final identities = SSHKeyPair.fromPem(privateKeyPem);
  SSHSocket socket;
  try {
    socket = await SSHSocket.connect(sshHost, sshPort, timeout: timeout);
  } on Object catch (error) {
    return SshProbeUnreachable('$error');
  }

  HostKeyVerdict? observedVerdict;
  String? observedType;
  String? observedFingerprint;

  final client = SSHClient(
    socket,
    username: sshUser,
    identities: identities,
    algorithms: sshAlgorithmsFor(kexPolicy),
    keepAliveInterval: null,
    onVerifyHostKey: (type, fingerprint) {
      observedType = type;
      observedFingerprint = formatHostKeyFingerprint(fingerprint);
      observedVerdict = verifyPinnedHostKey(
        pinnedFingerprint: pinnedFingerprint,
        pinnedKeyType: pinnedKeyType,
        actualKeyType: type,
        actualFingerprint: observedFingerprint!,
      );
      return observedVerdict is HostKeyMatched;
    },
  );

  try {
    await client.authenticated.timeout(timeout);
    return SshProbeReady(
      keyType: observedType ?? '',
      fingerprint: observedFingerprint ?? '',
    );
  } on Object catch (error) {
    // dartssh2 aborts `authenticated` with an auth-abort error when
    // `onVerifyHostKey` returns false, so check the recorded verdict first.
    switch (observedVerdict) {
      case HostKeyUnknown(:final keyType, :final fingerprint):
        return SshProbeHostKeyUnknown(keyType: keyType, fingerprint: fingerprint);
      case HostKeyChanged(:final expectedFingerprint, :final actualFingerprint, :final keyType):
        return SshProbeHostKeyChanged(
          expectedFingerprint: expectedFingerprint,
          actualFingerprint: actualFingerprint,
          keyType: keyType,
        );
      case HostKeyMatched() || null:
        break;
    }
    final underlying = error is SSHAuthAbortError ? (error.reason ?? error) : error;
    if (underlying is SSHHostkeyError) {
      return SshProbeUnreachable('$underlying');
    }
    final text = '$underlying';
    if (kexPolicy == SshKexPolicy.postQuantumOnly && _isKexNegotiationFailure(text)) {
      return SshProbePostQuantumUnsupported(text);
    }
    if (underlying is SSHAuthError) {
      return SshProbeAuthFailed(text);
    }
    return SshProbeUnreachable(text);
  } finally {
    client.close();
  }
}

bool _isKexNegotiationFailure(String message) {
  final lower = message.toLowerCase();
  return lower.contains('kex') ||
      lower.contains('key exchange') ||
      lower.contains('no matching');
}
