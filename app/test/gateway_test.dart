import 'dart:async';
import 'dart:io';

import 'package:redil/gateway/gateway.dart';
import 'package:redil/proto/messages.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_gateway.dart';

const _hello = Hello(proto: 1, client: 'phone');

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

  test('an attempt overtaken by Retry now closes instead of saying Hello too', () async {
    final gw = await FakeGateway.start();
    var calls = 0;
    final client = GatewayClient(
      connect: () async {
        calls += 1;
        if (calls == 1) await Future<void>.delayed(const Duration(milliseconds: 150));
        return SocketChannel.connect('127.0.0.1', gw.port);
      },
      hello: _hello,
    );
    final welcomes = <Welcome>[];
    final sub = client.messages.listen((m) {
      if (m is Welcome) welcomes.add(m);
    });

    client.start();
    client.retryNow();
    await _settle(400);

    expect(calls, 2);
    expect(gw.hellos, hasLength(1), reason: 'the slow attempt must not open a second gateway');
    expect(welcomes, hasLength(1));

    await sub.cancel();
    await client.dispose();
    await gw.stop();
  });

  test('a line this build does not know is skipped, and the link stays up', () async {
    final gw = await FakeGateway.start(welcomeLine: '{"type":"future"}');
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
    expect(seen.whereType<FleetMsg>(), hasLength(1), reason: 'the line after the unknown one still arrives');
    expect(gw.connections, 1, reason: 'an unknown line is not a reason to redial');
    expect(statuses.whereType<GatewayWaiting>(), isEmpty);
    await sub.cancel();
    await ssub.cancel();
    await client.dispose();
    await gw.stop();
  });

  test('a socket the host says nothing on is never live, and backs off further each time', () async {
    // The phone's forward accepts on loopback with no network behind it.
    final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final held = <Socket>[];
    silent.listen((socket) {
      held.add(socket);
      socket.listen((_) {});
    });
    final client = GatewayClient(
      connect: () => SocketChannel.connect('127.0.0.1', silent.port),
      hello: _hello,
      attemptTimeout: const Duration(milliseconds: 60),
      aggressiveBackoff: const [],
      backoff: const [Duration(milliseconds: 40), Duration(milliseconds: 70)],
    );
    final statuses = <GatewayStatus>[];
    final sub = client.statuses.listen(statuses.add);

    client.start();
    await _settle(30);
    expect(client.send(const Watch('w1:p1')), isFalse, reason: 'nothing is sent to a host that has not answered');
    await _settle(300);

    expect(statuses.whereType<GatewayLive>(), isEmpty);
    expect(
      statuses.whereType<GatewayWaiting>().map((s) => s.remaining).take(2),
      [const Duration(milliseconds: 40), const Duration(milliseconds: 70)],
    );

    await sub.cancel();
    await client.dispose();
    for (final socket in held) {
      socket.destroy();
    }
    await silent.close();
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
        aggressiveBackoff: const [],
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

  test('a live link that drops waits the first delay again, not the one after', () async {
    var refused = false;
    final gw = await FakeGateway.start();
    final client = GatewayClient(
      connect: () async {
        if (!refused) {
          refused = true;
          throw const SocketException('refused');
        }
        return SocketChannel.connect('127.0.0.1', gw.port);
      },
      hello: _hello,
      aggressiveBackoff: const [],
      backoff: const [Duration(milliseconds: 40), Duration(seconds: 5)],
    );
    final waits = <Duration>[];
    final sub = client.statuses.listen((s) {
      if (s is GatewayWaiting) waits.add(s.remaining);
    });
    client.start();
    await _settle(200);
    expect(gw.connections, 1);

    await gw.dropConnections();
    await _settle(200);
    expect(gw.connections, 2, reason: 'the redial came after the first delay, not the 5 s one');
    expect(waits, [const Duration(milliseconds: 40), const Duration(milliseconds: 40)]);
    await sub.cancel();
    await client.dispose();
    await gw.stop();
  });

  /// A client every attempt of which is refused until [reachable] is set.
  ({GatewayClient client, List<GatewayStatus> seen, int Function() attempts}) refused() {
    var attempts = 0;
    final client = GatewayClient(
      connect: () async {
        attempts += 1;
        throw const SocketException('refused');
      },
      hello: _hello,
    );
    final seen = <GatewayStatus>[];
    client.statuses.listen(seen.add);
    return (client: client, seen: seen, attempts: () => attempts);
  }

  void spendAggressive(FakeAsync async) {
    async.elapse(const Duration(milliseconds: 1500));
    async.flushMicrotasks();
  }

  test('three redials at 0, 0.5 and 1 s stay Attempting, then the backoff starts', () {
    fakeAsync((async) {
      final g = refused();
      g.client.start();
      async.elapse(Duration.zero);
      expect(g.attempts(), 2);
      async.elapse(const Duration(milliseconds: 499));
      expect(g.attempts(), 2);
      async.elapse(const Duration(milliseconds: 1));
      expect(g.attempts(), 3);
      async.elapse(const Duration(milliseconds: 999));
      expect(g.attempts(), 3);
      expect(g.seen, everyElement(isA<Attempting>()));
      expect(g.client.status, isA<Attempting>());
      async.elapse(const Duration(milliseconds: 1));
      expect(g.attempts(), 4);
      expect((g.client.status as GatewayWaiting).remaining, const Duration(seconds: 5));
      g.client.dispose();
      async.flushMicrotasks();
    });
  });

  test('Retry now gives three fresh redials', () {
    fakeAsync((async) {
      final g = refused();
      g.client.start();
      spendAggressive(async);
      expect(g.client.status, isA<GatewayWaiting>());

      g.client.retryNow();
      spendAggressive(async);
      expect(g.attempts(), 8);
      expect((g.client.status as GatewayWaiting).remaining, const Duration(seconds: 5));
      g.client.dispose();
      async.flushMicrotasks();
    });
  });

  test('in the background nothing redials or counts, and coming back redials at once', () {
    fakeAsync((async) {
      final g = refused();
      g.client.setBackgrounded(true);
      g.client.start();
      async.elapse(const Duration(minutes: 5));
      expect(g.attempts(), 1);
      expect(g.client.status, isA<Attempting>());

      g.client.setBackgrounded(false);
      spendAggressive(async);
      expect(g.attempts(), 5, reason: 'all three redials were still there to spend');
      g.client.dispose();
      async.flushMicrotasks();
    });
  });

  test('a backoff wait is held in the background and skipped on the way back', () {
    fakeAsync((async) {
      final g = refused();
      g.client.start();
      spendAggressive(async);
      expect(g.attempts(), 4);

      g.client.setBackgrounded(true);
      async.elapse(const Duration(minutes: 5));
      expect(g.attempts(), 4);

      g.client.setBackgrounded(false);
      async.flushMicrotasks();
      expect(g.attempts(), 5);
      g.client.dispose();
      async.flushMicrotasks();
    });
  });

  /// onShow then onResume, milliseconds apart.
  void shownTwice(GatewayClient client) => client
    ..setBackgrounded(false)
    ..setBackgrounded(false);

  test('coming back leaves a connect or an unanswered channel in flight', () {
    fakeAsync((async) {
      var calls = 0;
      final dial = Completer<GatewayChannel>();
      final client = GatewayClient(
        connect: () {
          calls += 1;
          return dial.future;
        },
        hello: _hello,
      );
      client.start();
      shownTwice(client);
      async.flushMicrotasks();
      expect(calls, 1);

      dial.complete(_SilentChannel());
      async.flushMicrotasks();
      shownTwice(client);
      async.flushMicrotasks();
      expect(calls, 1);
      client.dispose();
      async.flushMicrotasks();
    });
  });

  test('coming back during a backoff dials once, however often it is reported', () {
    fakeAsync((async) {
      var calls = 0;
      final dial = Completer<GatewayChannel>();
      final client = GatewayClient(
        connect: () async {
          calls += 1;
          if (calls <= 4) throw const SocketException('refused');
          return dial.future;
        },
        hello: _hello,
      );
      client.start();
      spendAggressive(async);
      expect(client.status, isA<GatewayWaiting>());

      client.setBackgrounded(true);
      shownTwice(client);
      async.flushMicrotasks();
      expect(calls, 5);
      client.dispose();
      dial.complete(_SilentChannel());
      async.flushMicrotasks();
    });
  });

  test('a live link stays up through the background; one dropped there redials on return', () async {
    final gw = await FakeGateway.start();
    final client = GatewayClient(
      connect: () => SocketChannel.connect('127.0.0.1', gw.port),
      hello: _hello,
    );
    client.start();
    await _settle();

    client
      ..setBackgrounded(true)
      ..setBackgrounded(false);
    await _settle();
    expect(gw.connections, 1);
    expect(client.send(const Watch('w1:p1')), isTrue);

    client.setBackgrounded(true);
    final statuses = <GatewayStatus>[];
    final sub = client.statuses.listen(statuses.add);
    await gw.dropConnections();
    await _settle(300);
    expect(gw.connections, 1);
    expect(statuses.single, isA<Attempting>());

    client.setBackgrounded(false);
    await _settle();
    expect(gw.connections, 2);
    expect(statuses.last, isA<GatewayLive>());

    await sub.cancel();
    await client.dispose();
    await gw.stop();
  });

  test('a channel the host never answers on is reported; a refused connect is not', () {
    fakeAsync((async) {
      var calls = 0;
      var unanswered = 0;
      final client = GatewayClient(
        connect: () async {
          calls += 1;
          if (calls == 1) throw const SocketException('refused');
          return _SilentChannel();
        },
        hello: _hello,
        onAttemptFailed: () => unanswered += 1,
      );
      client.start();
      async.elapse(Duration.zero);
      expect(unanswered, 0);
      async.elapse(const Duration(seconds: 5));
      expect(unanswered, 1);
      client.dispose();
      async.flushMicrotasks();
    });
  });

  test('a refused Hello is not an answer, so it still backs off', () async {
    final gw = await FakeGateway.start(welcomeLine: '{"type":"refused","reason":"old"}', fleetLine: '');
    final client = GatewayClient(
      connect: () => SocketChannel.connect('127.0.0.1', gw.port),
      hello: _hello,
      aggressiveBackoff: const [],
    );
    final seen = <GatewayStatus>[];
    final sub = client.statuses.listen(seen.add);
    client.start();
    await _settle();
    await gw.dropConnections();
    await _settle();
    expect(seen.whereType<GatewayLive>(), isEmpty);
    expect(seen.last, isA<GatewayWaiting>());
    await sub.cancel();
    await client.dispose();
    await gw.stop();
  });
}

final class _SilentChannel implements GatewayChannel {
  final _lines = StreamController<String>();

  @override
  Stream<String> get lines => _lines.stream;

  @override
  void send(String line) {}

  @override
  Future<void> close() => _lines.close();
}
