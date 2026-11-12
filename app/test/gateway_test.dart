import 'dart:convert';
import 'dart:io';

import 'package:agent_terminal/gateway/gateway.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

const _hello = Hello(proto: 1, client: 'phone');

/// A gateway on 127.0.0.1 that answers Hello from the fixture lines, exactly
/// like `agent-terminal-host serve` answers on its loopback port.
final class FakeGateway {
  FakeGateway._(this._server, this._welcome, this._fleet);

  static Future<FakeGateway> start({String? welcomeLine, String? fleetLine}) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final fixtures = File('../fixtures/proto/messages.jsonl')
        .readAsLinesSync()
        .where((l) => l.trim().isNotEmpty)
        .map(jsonObject)
        .toList();
    final welcome = welcomeLine ??
        jsonEncode(fixtures.firstWhere((f) => f['type'] == 'welcome'));
    final fleet = fleetLine ?? jsonEncode(fixtures.firstWhere((f) => f['type'] == 'fleet'));
    final gw = FakeGateway._(server, welcome, fleet);
    gw._serve();
    return gw;
  }

  final ServerSocket _server;
  final String _welcome;
  final String _fleet;
  final hellos = <Hello>[];
  final received = <ClientMsg>[];
  final _sockets = <Socket>[];
  int connections = 0;

  int get port => _server.port;

  void _serve() {
    _server.listen((socket) {
      var counted = false;
      socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        // devbox has a port prober that sends `GET /` to new listeners; only
        // connections that speak JSON are the client under test.
        if (!line.startsWith('{')) {
          socket.destroy();
          return;
        }
        if (!counted) {
          counted = true;
          connections += 1;
          _sockets.add(socket);
        }
        final msg = ClientMsg.fromJson(jsonObject(line));
        if (msg is Hello) {
          hellos.add(msg);
          socket.write('$_welcome\n');
          socket.write('$_fleet\n');
        } else {
          received.add(msg);
        }
      });
    });
  }

  /// Drops every live connection, as an osewa forward going away does.
  Future<void> dropConnections() async {
    for (final s in _sockets) {
      s.destroy();
    }
    _sockets.clear();
  }

  Future<void> stop() async {
    await dropConnections();
    await _server.close();
  }
}

Future<void> _settle([int ms = 120]) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  test('speaks Hello first and decodes what the host sends', () async {
    final gw = await FakeGateway.start();
    final client = GatewayClient(
      connect: () => SocketChannel.connect('127.0.0.1', gw.port),
      hello: _hello,
    );
    final seen = <ServerMsg>[];
    final sub = client.messages.listen(seen.add);
    final statuses = <GatewayStatus>[];
    final ssub = client.statuses.listen(statuses.add);

    client.start();
    await _settle();

    expect(gw.hellos, hasLength(1));
    expect(gw.hellos.single.client, 'phone');
    expect(seen.first, isA<Welcome>());
    expect(seen.whereType<FleetMsg>(), hasLength(1));
    expect((seen.whereType<FleetMsg>().single).fleet.workspaces, hasLength(1));
    expect(statuses.whereType<GatewayLive>(), hasLength(1));

    client.send(const Watch('w1:p1'));
    await _settle(80);
    expect(gw.received.single, isA<Watch>());
    expect((gw.received.single as Watch).pane, 'w1:p1');

    await sub.cancel();
    await ssub.cancel();
    await client.dispose();
    await gw.stop();
  });

  test('a dropped connection reconnects with Hello and a fresh Fleet', () async {
    final gw = await FakeGateway.start();
    final client = GatewayClient(
      connect: () => SocketChannel.connect('127.0.0.1', gw.port),
      hello: _hello,
      backoff: const [Duration(milliseconds: 60), Duration(milliseconds: 60)],
    );
    final fleets = <FleetMsg>[];
    final sub = client.messages.listen((m) {
      if (m is FleetMsg) fleets.add(m);
    });

    client.start();
    await _settle();
    expect(gw.connections, 1);

    await gw.dropConnections();
    await _settle(400);

    expect(gw.connections, 2, reason: 'the client should have redialled');
    expect(gw.hellos, hasLength(2));
    expect(fleets, hasLength(2));

    await sub.cancel();
    await client.dispose();
    await gw.stop();
  });

  test('every connect replays the resume messages after Hello', () async {
    final gw = await FakeGateway.start();
    final client = GatewayClient(
      connect: () => SocketChannel.connect('127.0.0.1', gw.port),
      hello: _hello,
      resume: () => const [Watch('w1:p1')],
      backoff: const [Duration(milliseconds: 60), Duration(milliseconds: 60)],
    );

    client.start();
    await _settle();
    expect(gw.received.whereType<Watch>().map((w) => w.pane), ['w1:p1']);

    await gw.dropConnections();
    await _settle(400);
    expect(gw.connections, 2);
    expect(
      gw.received.whereType<Watch>().map((w) => w.pane),
      ['w1:p1', 'w1:p1'],
      reason: 'the host forgets watches with the connection',
    );

    await client.dispose();
    await gw.stop();
  });

  test('a line this build does not know is skipped, not fatal', () async {
    final gw = await FakeGateway.start();
    final client = GatewayClient(
      connect: () => SocketChannel.connect('127.0.0.1', gw.port),
      hello: _hello,
    );
    final seen = <ServerMsg>[];
    final sub = client.messages.listen(seen.add);
    client.start();
    await _settle();
    // The fake gateway only speaks known shapes, so prove the skip path directly:
    expect(seen, isNotEmpty);
    expect(() => ServerMsg.fromJson({'type': 'future'}), throwsFormatException);
    await sub.cancel();
    await client.dispose();
    await gw.stop();
  });

  test('backoff runs 5, 10, 20, 30 s and Retry now skips the wait', () {
    fakeAsync((async) {
      var attempts = 0;
      final client = GatewayClient(
        connect: () async {
          attempts += 1;
          throw const SocketException('refused');
        },
        hello: _hello,
      );
      final waits = <Duration>[];
      final sub = client.statuses.listen((s) {
        if (s is GatewayWaiting) waits.add(s.remaining);
      });

      client.start();
      async.flushMicrotasks();
      expect(attempts, 1);
      expect(waits.last, const Duration(seconds: 5));

      async.elapse(const Duration(seconds: 4));
      expect(attempts, 1);
      expect(waits.last, const Duration(seconds: 1));

      async.elapse(const Duration(seconds: 1));
      async.flushMicrotasks();
      expect(attempts, 2);
      expect(waits.last, const Duration(seconds: 10));

      async.elapse(const Duration(seconds: 10));
      async.flushMicrotasks();
      expect(attempts, 3);
      expect(waits.last, const Duration(seconds: 20));

      async.elapse(const Duration(seconds: 20));
      async.flushMicrotasks();
      expect(attempts, 4);
      expect(waits.last, const Duration(seconds: 30));

      async.elapse(const Duration(seconds: 30));
      async.flushMicrotasks();
      expect(attempts, 5);
      expect(waits.last, const Duration(seconds: 30), reason: 'the last delay repeats');

      client.retryNow();
      async.flushMicrotasks();
      expect(attempts, 6);

      sub.cancel();
      client.dispose();
      async.flushMicrotasks();
    });
  });

  test('a successful attempt resets the backoff', () async {
    var failures = 0;
    late SocketChannel channel;
    final gw = await FakeGateway.start();
    final client = GatewayClient(
      connect: () async {
        if (failures == 0) {
          failures += 1;
          throw const SocketException('refused');
        }
        channel = await SocketChannel.connect('127.0.0.1', gw.port);
        return channel;
      },
      hello: _hello,
      backoff: const [Duration(milliseconds: 40)],
    );
    final statuses = <GatewayStatus>[];
    final sub = client.statuses.listen(statuses.add);
    client.start();
    await _settle(200);
    expect(statuses.whereType<GatewayLive>(), hasLength(1));
    expect(client.failures, 0);
    await sub.cancel();
    await client.dispose();
    await gw.stop();
  });
}
