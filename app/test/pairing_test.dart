import 'dart:convert';

import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/pairing/pair_store.dart';
import 'package:agent_terminal/pairing/pairing_service.dart';
import 'package:agent_terminal/proto/pair.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

PairCode _code({int expiresIn = 60}) => PairCode(
      v: 1,
      host: 'devbox',
      addr: '100.89.161.105:7322',
      serverKey: 'k4qDUOVAGX3xoOykwJQ2+Jc+kOuvNuCK+obw4QIrpMA=',
      session: 'pi',
      token: 't0k3n',
      expires: DateTime.now().add(Duration(seconds: expiresIn)).millisecondsSinceEpoch ~/ 1000,
      pairUrl: 'https://devbox.tail5b0feb.ts.net:8455/pair',
      gatewayPort: 7461,
    );

PairingService _service(
  http.Client client, {
  PairStore? store,
  DateTime Function()? now,
}) =>
    PairingService(
      native: FakeAtNative(),
      store: store ?? MemoryPairStore(),
      deviceName: 'Pixel',
      client: client,
      now: now,
    );

void main() {
  test('a paired result is saved with the host, key and gateway port', () async {
    final store = MemoryPairStore();
    late Map<String, Object?> sentBody;
    final service = _service(
      MockClient((request) async {
        expect(request.url.toString(), 'https://devbox.tail5b0feb.ts.net:8455/pair');
        sentBody = jsonDecode(request.body) as Map<String, Object?>;
        return http.Response(jsonEncode({'result': 'paired', 'server_key': 'srv', 'port': 7322}), 200);
      }),
      store: store,
    );

    final outcome = await service.pair(_code());
    expect(outcome, isA<PairSucceeded>());
    final pairing = (outcome as PairSucceeded).pairing;
    expect(pairing.host, 'devbox');
    expect(pairing.session, 'pi');
    expect(pairing.gatewayPort, 7461);
    expect(pairing.serverKey, 'srv');
    expect(pairing.addr, '100.89.161.105:7322');
    expect(pairing.deviceKeyPkcs8, isNotEmpty);
    expect(pairing.clientId, isNotEmpty);

    expect(sentBody['device_name'], 'Pixel');
    expect(sentBody['token'], 't0k3n');
    expect(sentBody['key'], isA<String>());

    expect((await store.read())!.host, 'devbox');
  });

  test('a second pairing keeps the install\'s client id', () async {
    final store = MemoryPairStore();
    final client = MockClient(
      (_) async => http.Response(jsonEncode({'result': 'paired', 'server_key': 'srv', 'port': 7322}), 200),
    );
    final first = await _service(client, store: store).pair(_code());
    final second = await _service(client, store: store).pair(_code());
    expect(
      (first as PairSucceeded).pairing.clientId,
      (second as PairSucceeded).pairing.clientId,
    );
  });

  test('pairing a second host keeps a pre-upgrade pairing in secure storage', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final original = await _service(MockClient(
      (_) async => http.Response('{"result":"paired","server_key":"first","port":7322}', 200),
    )).pair(_code()) as PairSucceeded;
    FlutterSecureStorage.setMockInitialValues({'at.pairing': original.pairing.encode()});
    final result = await _service(
      MockClient(
        (_) async => http.Response('{"result":"paired","server_key":"second","port":7322}', 200),
      ),
      store: SecurePairStore(),
    ).pair(_code()) as PairSucceeded;

    final hosts = await SecurePairStore().readHosts();
    expect(hosts.map((host) => host.id), [result.pairing.id, original.pairing.id]);
    expect(hosts.last.deviceKeyPkcs8, original.pairing.deviceKeyPkcs8);
  });

  test('an expired code never leaves the phone', () async {
    var called = false;
    final service = _service(MockClient((_) async {
      called = true;
      return http.Response('{}', 200);
    }));
    final outcome = await service.pair(_code(expiresIn: -1));
    expect(outcome, isA<PairFailed>());
    expect((outcome as PairFailed).kind, PairProblemKind.expired);
    expect(called, isFalse);
  });

  test('a host that does not answer reads as unreachable', () async {
    final service = _service(MockClient((_) async => throw const SocketExceptionStub()));
    final outcome = await service.pair(_code());
    expect((outcome as PairFailed).kind, PairProblemKind.unreachable);
  });

  test('a non-2xx answer reads as unreachable', () async {
    final service = _service(MockClient((_) async => http.Response('nope', 502)));
    final outcome = await service.pair(_code());
    expect((outcome as PairFailed).kind, PairProblemKind.unreachable);
  });

  test('a refusal keeps the host\'s reason', () async {
    final service = _service(
      MockClient((_) async => http.Response(jsonEncode({'result': 'refused', 'reason': 'used'}), 200)),
    );
    final outcome = await service.pair(_code());
    expect((outcome as PairFailed).kind, PairProblemKind.refused);
    expect(outcome.reason, 'used');
  });

  test('the host expiring the token mid-flight is an expiry, not a refusal', () async {
    final service = _service(MockClient((_) async => http.Response(jsonEncode({'result': 'expired'}), 200)));
    final outcome = await service.pair(_code());
    expect((outcome as PairFailed).kind, PairProblemKind.expired);
  });

  group('links', () {
    test('a pasted link pairs like a scan', () async {
      final service = _service(
        MockClient((_) async => http.Response(jsonEncode({'result': 'paired', 'server_key': 's', 'port': 7322}), 200)),
      );
      final outcome = await service.pairFromLink(PairLink.encode(_code()));
      expect(outcome, isA<PairSucceeded>());
    });

    test('anything else is not a code', () async {
      final service = _service(MockClient((_) async => http.Response('{}', 200)));
      final outcome = await service.pairFromLink('https://example.com');
      expect((outcome as PairFailed).kind, PairProblemKind.notACode);
    });

    test('a pair link with a broken payload is named as such', () async {
      final service = _service(MockClient((_) async => http.Response('{}', 200)));
      final outcome = await service.pairFromLink('agentterminal://pair?d=bm90IGpzb24');
      expect((outcome as PairFailed).kind, PairProblemKind.badPayload);
    });
  });
}

final class SocketExceptionStub implements Exception {
  const SocketExceptionStub();
}
