import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:at_native/at_native.dart';
import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/widgets.dart' show Key, ValueChanged, Widget;
import 'package:flutter_test/flutter_test.dart';
import 'package:redil/app_controller.dart';
import 'package:redil/native/fake_at_native.dart';
import 'package:redil/pairing/pair_store.dart';
import 'package:redil/pairing/saved_pairing.dart';
import 'package:redil/ssh/ssh_key.dart';
import 'package:redil/ssh/ssh_link.dart';
import 'package:redil/ssh/ssh_policy.dart';
import 'package:redil/state/app_state.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/state/settings.dart';

import 'support/fake_gateway.dart';

void main() {
  group('ssh_key', () {
    test('generates an Ed25519 keypair that parses back with identical public key and fingerprint', () async {
      final generated = await generateSshKeyPair(comment: 'redil-test');
      expect(generated.privateKeyPem, contains('-----BEGIN OPENSSH PRIVATE KEY-----'));
      expect(generated.publicKeyOpenSsh, startsWith('ssh-ed25519 '));
      expect(generated.publicKeyOpenSsh, endsWith(' redil-test'));
      expect(generated.fingerprint, startsWith('SHA256:'));
      expect(generated.fingerprint, isNot(endsWith('=')));

      final parsed = parseSshKeyPair(generated.privateKeyPem);
      expect(parsed.publicKeyOpenSsh, generated.publicKeyOpenSsh);
      expect(parsed.fingerprint, generated.fingerprint);
    });

    test('rejects invalid private key PEM', () {
      expect(() => parseSshKeyPair('not a pem key'), throwsFormatException);
    });
  });

  group('ssh_policy', () {
    test('postQuantumOnly offers only mlkem768x25519-sha256 and modern AEAD/ETM algorithms', () {
      final alg = sshAlgorithmsFor(SshKexPolicy.postQuantumOnly);
      expect(alg.kex, [SSHKexType.mlkem768x25519]);
      expect(alg.hostkey, isNot(contains(SSHHostkeyType.rsaSha1)));
      expect(alg.cipher, everyElement(isIn([
        SSHCipherType.chacha20poly1305,
        SSHCipherType.aes256gcm,
        SSHCipherType.aes128gcm,
      ])));
      expect(alg.mac, [SSHMacType.hmacSha256Etm, SSHMacType.hmacSha512Etm]);
    });

    test('verifyPinnedHostKey distinguishes unknown, matched and changed keys', () {
      const fp = 'SHA256:abc123';
      expect(
        verifyPinnedHostKey(
          pinnedFingerprint: null,
          actualKeyType: 'ssh-ed25519',
          actualFingerprint: fp,
        ),
        isA<HostKeyUnknown>()
            .having((v) => v.fingerprint, 'fingerprint', fp)
            .having((v) => v.keyType, 'keyType', 'ssh-ed25519'),
      );

      expect(
        verifyPinnedHostKey(
          pinnedFingerprint: fp,
          pinnedKeyType: 'ssh-ed25519',
          actualKeyType: 'ssh-ed25519',
          actualFingerprint: fp,
        ),
        isA<HostKeyMatched>(),
      );

      expect(
        verifyPinnedHostKey(
          pinnedFingerprint: fp,
          pinnedKeyType: 'ssh-ed25519',
          actualKeyType: 'ssh-ed25519',
          actualFingerprint: 'SHA256:different',
        ),
        isA<HostKeyChanged>()
            .having((v) => v.expectedFingerprint, 'expected', fp)
            .having((v) => v.actualFingerprint, 'actual', 'SHA256:different'),
      );

      expect(
        verifyPinnedHostKey(
          pinnedFingerprint: fp,
          pinnedKeyType: 'ssh-ed25519',
          actualKeyType: 'rsa-sha2-512',
          actualFingerprint: fp,
        ),
        isA<HostKeyChanged>(),
      );
    });

    test('shellQuoteArgv safely quotes metacharacters and single quotes', () {
      expect(
        shellQuoteArgv(['redil', 'mirror', "w1:p1; rm -rf / 'x' \$HOME"]),
        r"'redil' 'mirror' 'w1:p1; rm -rf / '\''x'\'' $HOME'",
      );
      expect(shellQuoteArgv(['', 'a']), "'' 'a'");
    });
  });

  group('SshLink reconnect', () {
    late SshKeyPair key;
    setUpAll(() async => key = await generateSshKeyPair(comment: 'redil-retry'));

    /// Only connections that open with an SSH banner are the client under test:
    /// devbox probes new loopback listeners with `GET /`.
    void countSsh(Socket socket, void Function() onSsh, {required bool drop}) {
      var seen = false;
      addTearDown(socket.destroy);
      socket.listen(
        (bytes) {
          if (seen) return;
          seen = true;
          final isSsh = bytes.length >= 4 &&
              bytes[0] == 0x53 &&
              bytes[1] == 0x53 &&
              bytes[2] == 0x48 &&
              bytes[3] == 0x2d;
          if (!isSsh) {
            socket.destroy();
            return;
          }
          onSsh();
          if (drop) socket.destroy();
        },
        onError: (_) {},
      );
    }

    /// A server that hangs up on every client, counting them.
    Future<({SshLink link, int Function() dials})> start({bool backgrounded = false}) async {
      var dials = 0;
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((socket) => countSsh(socket, () => dials += 1, drop: true));
      final link = SshLink(
        options: SshLinkOptions(
          sshHost: '127.0.0.1',
          sshPort: server.port,
          sshUser: 'nobody',
          privateKeyPem: key.privateKeyPem,
          hostKeyFingerprint: 'SHA256:none',
          aggressiveBackoff: const [Duration.zero, Duration(milliseconds: 20), Duration(milliseconds: 40)],
          backoff: const [Duration(seconds: 30)],
        ),
        native: FakeAtNative(),
      );
      addTearDown(link.close);
      if (backgrounded) link.setBackgrounded(true);
      return (link: link, dials: () => dials);
    }

    Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 600));

    test('redials three times at once, then backs off; waking redials again', () async {
      final s = await start();
      await settle();
      expect(s.dials(), 4);
      expect(s.link.state, LinkState.reconnecting);

      s.link.setBackgrounded(false);
      await settle();
      expect(s.dials(), 8);
    });

    test('coming back leaves a connect in flight alone', () async {
      var dials = 0;
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      // Accepts and says nothing, so the handshake stays open.
      server.listen((socket) => countSsh(socket, () => dials += 1, drop: false));
      final link = SshLink(
        options: SshLinkOptions(
          sshHost: '127.0.0.1',
          sshPort: server.port,
          sshUser: 'nobody',
          privateKeyPem: key.privateKeyPem,
          hostKeyFingerprint: 'SHA256:none',
        ),
        native: FakeAtNative(),
      );
      addTearDown(link.close);
      await settle();
      link
        ..setBackgrounded(true)
        ..setBackgrounded(false)
        ..setBackgrounded(false);
      await settle();
      expect(dials, 1);
      expect(link.state, LinkState.connecting);
    });

    test('in the background a failed connect is not redialled until it wakes', () async {
      final s = await start(backgrounded: true);
      await settle();
      expect(s.dials(), 1);

      s.link.setBackgrounded(false);
      await settle();
      expect(s.dials(), 5);
    });
  });

  group('SavedPairing transport', () {
    test('legacy osewa JSON without transport decodes as osewa', () {
      final legacy = SavedPairing.fromJson({
        'host': 'devbox',
        'addr': '100.64.0.1:7322',
        'server_key': 'c2VydmVyLWtleQ==',
        'session': 'pi',
        'gateway_port': 7461,
        'device_key': base64Encode([1, 2, 3, 4]),
        'device_public_key': 'ZGV2aWNlLWtleQ==',
        'client_id': 'cid-1',
        'device_name': 'Phone',
        'paired_at': 1700000000000,
      });
      expect(legacy.transport, HostTransport.osewa);
      expect(legacy.ssh, isNull);
      expect(legacy.id, 'c2VydmVyLWtleQ==:7461');
      expect(legacy.toJson().containsKey('transport'), isFalse);
      expect(legacy.toJson().containsKey('ssh'), isFalse);
    });

    test('SSH pairing round-trips through JSON with postQuantumOnly default', () {
      final pairing = SavedPairing.ssh(
        host: 'devbox',
        ssh: const SshConfig(
          sshHost: '100.64.0.1',
          sshPort: 2222,
          sshUser: 'miguel',
          hostKeyFingerprint: 'SHA256:hostfp',
          hostKeyType: 'ssh-ed25519',
          privateKeyPem: '-----BEGIN OPENSSH PRIVATE KEY-----\ntest\n-----END OPENSSH PRIVATE KEY-----',
          publicKeyOpenSsh: 'ssh-ed25519 AAAAC3 redil',
        ),
        session: 'pi',
        clientId: 'cid-2',
        deviceName: 'Phone',
        pairedAt: DateTime.utc(2026, 12, 8),
      );
      final decoded = SavedPairing.decode(pairing.encode());
      expect(decoded, isNotNull);
      expect(decoded!.transport, HostTransport.ssh);
      expect(decoded.id, 'ssh:miguel@100.64.0.1:2222:7461');
      expect(decoded.ssh!.sshHost, '100.64.0.1');
      expect(decoded.ssh!.sshPort, 2222);
      expect(decoded.ssh!.sshUser, 'miguel');
      expect(decoded.ssh!.hostKeyFingerprint, 'SHA256:hostfp');
      expect(decoded.ssh!.hostKeyType, 'ssh-ed25519');
      expect(decoded.ssh!.kexPolicy, SshKexPolicy.postQuantumOnly);
    });
  });

  group(
    'OpenSSH post-quantum integration',
    () {
      late Directory tempDir;
      late SshKeyPair clientKey;
      late _ScratchSshd pqSshd;
      late _ScratchSshd classicalSshd;

      setUpAll(() async {
        tempDir = await Directory.systemTemp.createTemp('redil-ssh-test-');
        clientKey = await generateSshKeyPair(comment: 'redil-integration');
        pqSshd = await _ScratchSshd.start(
          dir: Directory('${tempDir.path}/pq')..createSync(),
          authorizedKeyLine: clientKey.publicKeyOpenSsh,
          kexAlgorithms: 'mlkem768x25519-sha256',
        );
        classicalSshd = await _ScratchSshd.start(
          dir: Directory('${tempDir.path}/classical')..createSync(),
          authorizedKeyLine: clientKey.publicKeyOpenSsh,
          kexAlgorithms: 'curve25519-sha256',
        );
      });

      tearDownAll(() async {
        await pqSshd.stop();
        await classicalSshd.stop();
        if (tempDir.existsSync()) {
          await tempDir.delete(recursive: true);
        }
      });

      test('probeSshHost enforces TOFU host-key pinning and post-quantum KEX', () async {
        final user = Platform.environment['USER'] ?? 'root';

        final unknown = await probeSshHost(
          sshHost: '127.0.0.1',
          sshPort: pqSshd.port,
          sshUser: user,
          privateKeyPem: clientKey.privateKeyPem,
        );
        expect(
          unknown,
          isA<SshProbeHostKeyUnknown>()
              .having((o) => o.fingerprint, 'fingerprint', pqSshd.hostFingerprint)
              .having((o) => o.keyType, 'keyType', 'ssh-ed25519'),
        );

        final changed = await probeSshHost(
          sshHost: '127.0.0.1',
          sshPort: pqSshd.port,
          sshUser: user,
          privateKeyPem: clientKey.privateKeyPem,
          pinnedFingerprint: 'SHA256:wrongfingerprint',
          pinnedKeyType: 'ssh-ed25519',
        );
        expect(
          changed,
          isA<SshProbeHostKeyChanged>()
              .having((o) => o.actualFingerprint, 'actual', pqSshd.hostFingerprint),
        );

        final ready = await probeSshHost(
          sshHost: '127.0.0.1',
          sshPort: pqSshd.port,
          sshUser: user,
          privateKeyPem: clientKey.privateKeyPem,
          pinnedFingerprint: pqSshd.hostFingerprint,
          pinnedKeyType: 'ssh-ed25519',
        );
        expect(
          ready,
          isA<SshProbeReady>()
              .having((o) => o.fingerprint, 'fingerprint', pqSshd.hostFingerprint),
        );

        final downgraded = await probeSshHost(
          sshHost: '127.0.0.1',
          sshPort: classicalSshd.port,
          sshUser: user,
          privateKeyPem: clientKey.privateKeyPem,
          pinnedFingerprint: classicalSshd.hostFingerprint,
          pinnedKeyType: 'ssh-ed25519',
        );
        expect(downgraded, isA<SshProbePostQuantumUnsupported>());

        final optIn = await probeSshHost(
          sshHost: '127.0.0.1',
          sshPort: classicalSshd.port,
          sshUser: user,
          privateKeyPem: clientKey.privateKeyPem,
          pinnedFingerprint: classicalSshd.hostFingerprint,
          pinnedKeyType: 'ssh-ed25519',
          kexPolicy: SshKexPolicy.preferPostQuantum,
        );
        expect(optIn, isA<SshProbeReady>());
      });

      test('SshLink forwards TCP and runs PTY sessions over mlkem768x25519-sha256', () async {
        final user = Platform.environment['USER'] ?? 'root';
        final echoServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(echoServer.close);
        echoServer.listen((socket) {
          socket.listen(
            socket.add,
            onDone: () => unawaited(socket.close()),
          );
        });

        final native = FakeAtNative();
        final link = SshLink(
          options: SshLinkOptions(
            sshHost: '127.0.0.1',
            sshPort: pqSshd.port,
            sshUser: user,
            privateKeyPem: clientKey.privateKeyPem,
            hostKeyFingerprint: pqSshd.hostFingerprint,
            hostKeyType: 'ssh-ed25519',
          ),
          native: native,
        );
        addTearDown(link.close);

        if (link.state != LinkState.connected) {
          await link.states.firstWhere((s) => s == LinkState.connected);
        }

        final changes = <LinkState>[];
        final changesSub = link.states.listen(changes.add);
        link
          ..setBackgrounded(true)
          ..setBackgrounded(false);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(changes, isEmpty, reason: 'a healthy client is never torn down');
        await changesSub.cancel();

        final localPort = await link.forward('127.0.0.1', echoServer.port);
        final client = await Socket.connect('127.0.0.1', localPort);
        addTearDown(client.destroy);
        client.write('hello-pq-ssh\n');
        final echoed = await utf8.decoder.bind(client).first;
        expect(echoed, contains('hello-pq-ssh'));

        final session = await link.openSession(
          argv: ['printf', 'redil-pty-ok'],
          tag: 'pane:test',
          cols: 80,
          rows: 24,
        );
        addTearDown(session.close);
        await session.sized;
        await _waitUntil(() => session.terminal.visibleText().contains('redil-pty-ok'));
        expect(session.terminal.visibleText(), contains('redil-pty-ok'));
      });

      test('AppController connects to gateway over SSH without opening osewa', () async {
        final user = Platform.environment['USER'] ?? 'root';
        final gateway = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(gateway.close);
        gateway.listen((socket) {
          socket
              .cast<List<int>>()
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .listen((line) {
            final msg = jsonDecode(line) as Map<String, Object?>;
            if (msg['type'] == 'hello') {
              socket.writeln(jsonEncode({
                'type': 'welcome',
                'proto': 1,
                'host': 'ssh-box',
                'session': 'pi',
                'mirror_argv': ['redil', 'mirror', '{pane}'],
              }));
              socket.writeln(jsonEncode({
                'type': 'fleet',
                'fleet': {
                  'revision': 1,
                  'workspaces': <Object?>[],
                },
              }));
            }
          });
        });

        final native = _NoOsewaNative();
        final pairing = SavedPairing.ssh(
          host: 'ssh-box',
          ssh: SshConfig(
            sshHost: '127.0.0.1',
            sshPort: pqSshd.port,
            sshUser: user,
            hostKeyFingerprint: pqSshd.hostFingerprint,
            hostKeyType: 'ssh-ed25519',
            privateKeyPem: clientKey.privateKeyPem,
            publicKeyOpenSsh: clientKey.publicKeyOpenSsh,
          ),
          session: 'pi',
          gatewayPort: gateway.port,
          clientId: 'cid-ssh',
          deviceName: 'Phone',
          pairedAt: DateTime.utc(2026, 12, 8),
        );

        final controller = AppController(
          native: native,
          pairStore: MemoryPairStore(pairing),
          settingsStore: MemorySettingsStore(),
        );
        addTearDown(controller.dispose);

        await controller.boot();
        await _waitUntil(() => controller.state.connection == Connection.live);
        expect(controller.state.host, 'ssh-box');
        expect(controller.state.session, 'pi');
        expect(native.osewaOpenCount, 0);
      });

      // A laptop asleep, a changed Wi-Fi or a NAT that forgot the flow: the
      // connection carries nothing either way and neither end is told.
      test('a silently dead SSH connection is dropped, redialled and watched again', () async {
        final gateway = await FakeGateway.start();
        addTearDown(gateway.stop);
        var posted = 'before the drop';
        gateway.channelFor = (watch) => [
              jsonEncode({
                'type': 'channel',
                'channel': watch.channel,
                'from': 0,
                'entries': [
                  {
                    'kind': 'message',
                    'id': '2',
                    'by': {'kind': 'you'},
                    'at': 1795340000,
                    'text': posted,
                  },
                ],
              }),
            ];
        final network = await _Network.start(pqSshd.port);
        addTearDown(network.stop);

        final controller = AppController(
          native: FakeAtNative(),
          pairStore: MemoryPairStore(SavedPairing.ssh(
            host: 'ssh-box',
            ssh: SshConfig(
              sshHost: '127.0.0.1',
              sshPort: network.port,
              sshUser: Platform.environment['USER'] ?? 'root',
              hostKeyFingerprint: pqSshd.hostFingerprint,
              hostKeyType: 'ssh-ed25519',
              privateKeyPem: clientKey.privateKeyPem,
              publicKeyOpenSsh: clientKey.publicKeyOpenSsh,
            ),
            session: 'pi',
            gatewayPort: gateway.port,
            clientId: 'cid-ssh',
            deviceName: 'Desk',
            pairedAt: DateTime.utc(2026, 12, 8),
          )),
          settingsStore: MemorySettingsStore(),
          sshKeepAlive: const Duration(milliseconds: 500),
        );
        addTearDown(controller.dispose);
        String? latest() => switch (controller.state.channels['nails']?.held.lastOrNull) {
              ChannelMessage(:final text) => text,
              _ => null,
            };

        await controller.boot();
        await _waitUntil(() => controller.state.connection == Connection.live);
        controller.watchChannel('nails');
        await _waitUntil(() => controller.state.channels['nails'] != null);

        // A link that answers is left alone.
        await Future<void>.delayed(const Duration(milliseconds: 1600));
        expect(gateway.connections, 1);

        final seen = <Connection>{};
        controller.addListener(() => seen.add(controller.state.connection));
        expect(latest(), 'before the drop');
        posted = 'after the drop';
        network.goDead();

        await _waitUntil(() => latest() == 'after the drop');
        expect(seen, contains(Connection.reconnecting), reason: 'the line says it dropped');
        await _waitUntil(() => controller.state.connection == Connection.live);
        expect(gateway.received.whereType<WatchChannel>(), hasLength(2));
      });

      test('a dead SSH connection is left behind the app, and found once it is back', () async {
        final network = await _Network.start(pqSshd.port);
        addTearDown(network.stop);
        final link = SshLink(
          options: SshLinkOptions(
            sshHost: '127.0.0.1',
            sshPort: network.port,
            sshUser: Platform.environment['USER'] ?? 'root',
            privateKeyPem: clientKey.privateKeyPem,
            hostKeyFingerprint: pqSshd.hostFingerprint,
            hostKeyType: 'ssh-ed25519',
            keepAliveInterval: const Duration(milliseconds: 500),
          ),
          native: FakeAtNative(),
        );
        addTearDown(link.close);
        await _waitUntil(() => link.state == LinkState.connected);

        link.setBackgrounded(true);
        network.goDead();
        await Future<void>.delayed(const Duration(milliseconds: 1600));
        expect(link.state, LinkState.connected);

        final changes = <LinkState>[];
        final sub = link.states.listen(changes.add);
        addTearDown(sub.cancel);
        link.setBackgrounded(false);
        await _waitUntil(() => changes.contains(LinkState.connected));
        expect(changes.first, LinkState.reconnecting);
      });
    },
    skip: _canRunLocalSshd() ? false : 'local /usr/sbin/sshd or ssh-keygen unavailable',
  );
}

/// A network path that can die without either end hearing of it.
final class _Network {
  _Network._(this._server, this._to) {
    _server.listen(_carry);
  }

  static Future<_Network> start(int to) async =>
      _Network._(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0), to);

  final ServerSocket _server;
  final int _to;
  final _sockets = <Socket>[];
  final _carrying = <List<bool>>[];

  int get port => _server.port;

  Future<void> _carry(Socket near) async {
    final alive = [true];
    _carrying.add(alive);
    final far = await Socket.connect('127.0.0.1', _to);
    _sockets..add(near)..add(far);
    void pipe(Socket from, Socket to) {
      unawaited(to.done.then((_) {}, onError: (Object _) {}));
      from.listen(
        (bytes) {
          if (alive.first) to.add(bytes);
        },
        onDone: () {
          if (alive.first) to.destroy();
        },
        onError: (Object _) {},
      );
    }

    pipe(near, far);
    pipe(far, near);
  }

  /// What is connected now carries nothing more; new connections work.
  void goDead() {
    for (final alive in _carrying) {
      alive.first = false;
    }
  }

  Future<void> stop() async {
    for (final socket in _sockets) {
      socket.destroy();
    }
    await _server.close();
  }
}

bool _canRunLocalSshd() =>
    Platform.isLinux &&
    File('/usr/sbin/sshd').existsSync() &&
    Process.runSync('which', ['ssh-keygen']).exitCode == 0;

Future<void> _waitUntil(
  bool Function() predicate, {
  Duration timeout = const Duration(seconds: 8),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (!predicate()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

/// Fails if [openLink] (osewa) is ever called while running an SSH-backed host.
final class _NoOsewaNative implements AtNative {
  final _inner = FakeAtNative();
  int osewaOpenCount = 0;

  @override
  String buildInfo() => _inner.buildInfo();

  @override
  DeviceKey generateKey() => _inner.generateKey();

  @override
  OsewaLink openLink(LinkOptions options) {
    osewaOpenCount += 1;
    throw StateError('osewa openLink must not be called for an SSH host');
  }

  @override
  WritableRawTerminal createTerminal({required int cols, required int rows}) =>
      _inner.createTerminal(cols: cols, rows: rows);

  @override
  Widget terminalView(
    RawTerminal terminal, {
    Key? key,
    ValueChanged<Uint8List>? onSend,
    TerminalZoom? zoom,
    void Function(int cols, int rows)? onResize,
  }) =>
      _inner.terminalView(
        terminal,
        key: key,
        onSend: onSend,
        zoom: zoom,
        onResize: onResize,
      );
}

final class _ScratchSshd {
  _ScratchSshd._(this._process, this.port, this.hostFingerprint);

  final Process _process;
  final int port;
  final String hostFingerprint;

  static Future<_ScratchSshd> start({
    required Directory dir,
    required String authorizedKeyLine,
    required String kexAlgorithms,
  }) async {
    final hostKeyPath = '${dir.path}/host_ed25519';
    final keygen = await Process.run('ssh-keygen', [
      '-q',
      '-t',
      'ed25519',
      '-N',
      '',
      '-f',
      hostKeyPath,
    ]);
    if (keygen.exitCode != 0) {
      throw StateError('ssh-keygen failed: ${keygen.stderr}');
    }
    final fpResult = await Process.run('ssh-keygen', ['-lf', '$hostKeyPath.pub', '-E', 'sha256']);
    if (fpResult.exitCode != 0) {
      throw StateError('ssh-keygen -lf failed: ${fpResult.stderr}');
    }
    final hostFingerprint = (fpResult.stdout as String).trim().split(RegExp(r'\s+'))[1];

    final authKeysPath = '${dir.path}/authorized_keys';
    final authFile = File(authKeysPath)..writeAsStringSync('$authorizedKeyLine\n');
    await Process.run('chmod', ['600', authFile.path]);

    // Reserve a free loopback port, then hand it to sshd.
    final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = probe.port;
    await probe.close();

    final configPath = '${dir.path}/sshd_config';
    File(configPath).writeAsStringSync('''
ListenAddress 127.0.0.1
Port $port
HostKey $hostKeyPath
AuthorizedKeysFile $authKeysPath
PidFile ${dir.path}/sshd.pid
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
UsePAM no
StrictModes no
AllowTcpForwarding yes
KexAlgorithms $kexAlgorithms
''');

    final process = await Process.start('/usr/sbin/sshd', ['-D', '-e', '-f', configPath]);
    await _waitForPort(port);
    return _ScratchSshd._(process, port, hostFingerprint);
  }

  static Future<void> _waitForPort(int port) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (DateTime.now().isBefore(deadline)) {
      try {
        final s = await Socket.connect('127.0.0.1', port, timeout: const Duration(milliseconds: 200));
        s.destroy();
        return;
      } on Object {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    }
    throw StateError('sshd did not listen on 127.0.0.1:$port in time');
  }

  Future<void> stop() async {
    _process.kill(ProcessSignal.sigterm);
    await _process.exitCode.timeout(
      const Duration(seconds: 3),
      onTimeout: () {
        _process.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
  }
}
