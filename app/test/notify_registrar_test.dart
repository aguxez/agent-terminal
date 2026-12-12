/// A phone paired with several hosts registers with every one of them, once
/// per change, and a host it left hears that it did.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:redil/native/fake_at_native.dart';
import 'package:redil/notify/key.dart';
import 'package:redil/notify/registrar.dart';
import 'package:redil/pairing/saved_pairing.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/state/app_state.dart';
import 'package:flutter_test/flutter_test.dart';

SavedPairing _pairing({String host = 'devbox', int gatewayPort = 7461}) => SavedPairing(
      host: host,
      addr: '127.0.0.1:7322',
      serverKey: 'k4qDUOVAGX3xoOykwJQ2+Jc+kOuvNuCK+obw4QIrpMA=',
      session: 'pi',
      gatewayPort: gatewayPort,
      deviceKeyPkcs8: Uint8List(32),
      devicePublicKey: 'ZmFrZQ==',
      clientId: 'client',
      deviceName: 'Pixel',
      pairedAt: DateTime.now(),
    );

Future<ServerSocket> _gateway(List<String> heard, List<String> Function(String line) reply) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  runZonedGuarded(
    () => server.listen((client) {
      client.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
        heard.add(line);
        for (final answer in reply(line)) {
          client.write('$answer\n');
        }
      }, onDone: client.destroy);
    }),
    (Object _, StackTrace _) {},
  );
  return server;
}

String _welcome({bool goalDoneNotes = false}) =>
    jsonEncode(Welcome(proto: 1, host: 'devbox', session: 'pi', mirrorArgv: const [], goalDoneNotes: goalDoneNotes).toJson());

void main() {
  late NotificationKeyPair key;

  setUp(() async => key = await newNotificationKeyPair());

  RegisterPushMsg? due(PushRegistrar registrar, String host, {Set<NotifyKind>? kinds, String? token = 'fcm'}) =>
      registrar.dueOffline(
        hostId: host,
        token: token,
        key: key,
        device: 'ZmFrZQ==',
        kinds: kinds ?? NotifyKind.values.toSet(),
        platform: PushPlatform.android,
      );

  test('each host is told once, and again only when what it was told changes', () {
    final registrar = PushRegistrar();
    expect(due(registrar, 'a'), isNotNull);
    expect(due(registrar, 'b'), isNotNull, reason: 'telling one host says nothing about the next');
    expect(due(registrar, 'a'), isNull);
    expect(due(registrar, 'a', kinds: {NotifyKind.approvals}), isNotNull, reason: 'the kinds changed');
    expect(due(registrar, 'b'), isNull);
  });

  test('a host forgotten, or one whose registration failed, is told again', () {
    final registrar = PushRegistrar();
    due(registrar, 'a');
    due(registrar, 'b');
    registrar.forgetHost('a');
    registrar.resetHost('b');
    expect(due(registrar, 'a'), isNotNull);
    expect(due(registrar, 'b'), isNotNull);
  });

  test('without a token nothing is registered anywhere', () {
    final registrar = PushRegistrar();
    expect(due(registrar, 'a', token: null), isNull);
    expect(due(registrar, 'a', token: ''), isNull);
  });

  test('the registration carries this pairing\'s device key', () {
    expect(due(PushRegistrar(), 'a')!.push.device, 'ZmFrZQ==');
  });

  test('a registration over a link of its own reaches that host and is kept', () async {
    final heard = <String>[];
    final server = await _gateway(heard, (line) {
      if (line.contains('"hello"')) return [_welcome()];
      final request = jsonDecode(line) as Map<String, Object?>;
      return [jsonEncode(PushRegisteredMsg(request['request']! as int).toJson())];
    });
    addTearDown(server.close);
    final message = due(PushRegistrar(), 'a')!;

    final outcome = await registerOffline(
      pairing: _pairing(gatewayPort: server.port),
      message: message,
      native: FakeAtNative(connectDelay: const Duration(milliseconds: 5)),
    );

    expect(outcome.failure, isNull);
    expect(heard.any((line) => line.contains('"register_push"') && line.contains('"device":"ZmFrZQ=="')), isTrue);
  });

  for (final knows in [false, true]) {
    test('over a link of its own, Finished goals is named only to a host that knows it ($knows)', () async {
      final heard = <String>[];
      final server = await _gateway(heard, (line) {
        if (line.contains('"hello"')) return [_welcome(goalDoneNotes: knows)];
        final request = jsonDecode(line) as Map<String, Object?>;
        return [jsonEncode(PushRegisteredMsg(request['request']! as int).toJson())];
      });
      addTearDown(server.close);

      await registerOffline(
        pairing: _pairing(gatewayPort: server.port),
        message: due(PushRegistrar(), 'a')!,
        native: FakeAtNative(connectDelay: const Duration(milliseconds: 5)),
      );

      final sent = heard.singleWhere((line) => line.contains('"register_push"'));
      expect(sent.contains('"done"'), knows);
      expect(sent, contains('"holds"'));
    });
  }

  test('over the live link, Finished goals waits for a host that knows it', () {
    final registrar = PushRegistrar();
    RegisterPushMsg? live({required bool knows}) => registrar.due(
          hostId: 'a',
          state: const AppState().copyWith(connection: Connection.live, goalDoneNotes: knows),
          token: 'fcm',
          key: key,
          device: 'ZmFrZQ==',
          kinds: NotifyKind.values.toSet(),
          platform: PushPlatform.android,
        );
    expect(live(knows: false)!.push.kinds, isNot(contains(NotifyKind.done)));
    expect(live(knows: true)!.push.kinds, contains(NotifyKind.done), reason: 'the host was updated');
  });

  test('a host that turns the registration down says why', () async {
    final server = await _gateway([], (line) {
      if (line.contains('"hello"')) return [_welcome()];
      final request = jsonDecode(line) as Map<String, Object?>;
      return [jsonEncode(PushFailedMsg(request: request['request']! as int, reason: 'this device is not enrolled with this host').toJson())];
    });
    addTearDown(server.close);

    final outcome = await registerOffline(
      pairing: _pairing(gatewayPort: server.port),
      message: due(PushRegistrar(), 'a')!,
      native: FakeAtNative(connectDelay: const Duration(milliseconds: 5)),
    );

    expect(outcome.failure, 'this device is not enrolled with this host');
  });

  test('leaving a host sends its unregistration over a link of its own', () async {
    final heard = <String>[];
    final server = await _gateway(heard, (line) {
      if (line.contains('"hello"')) return [_welcome()];
      return [jsonEncode(const PushRegisteredMsg(1).toJson())];
    });
    addTearDown(server.close);

    await unregisterOffline(
      pairing: _pairing(gatewayPort: server.port),
      key: key.publicKeyB64,
      native: FakeAtNative(connectDelay: const Duration(milliseconds: 5)),
    );

    expect(heard.any((line) => line.contains('"unregister_push"') && line.contains(key.publicKeyB64)), isTrue);
  });

  test('the host that is open registers over its live connection, one that is not live waits', () {
    final registrar = PushRegistrar();
    RegisterPushMsg? live(Connection connection) => registrar.due(
          hostId: 'a',
          state: const AppState().copyWith(connection: connection),
          token: 'fcm',
          key: key,
          device: 'ZmFrZQ==',
          kinds: NotifyKind.values.toSet(),
          platform: PushPlatform.android,
        );
    expect(live(Connection.connecting), isNull);
    expect(live(Connection.live), isNotNull);
    expect(live(Connection.live), isNull);
    expect(live(Connection.connecting), isNull, reason: 'a redial starts over');
    expect(live(Connection.live), isNotNull);
  });
}
