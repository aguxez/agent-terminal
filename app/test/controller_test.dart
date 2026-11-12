import 'dart:typed_data';

import 'package:agent_terminal/app_controller.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/pairing/pair_store.dart';
import 'package:agent_terminal/pairing/saved_pairing.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_gateway.dart';

const _turns =
    r'{"type":"turns","pane":"w1:p1","from":0,"turns":[{"kind":"you","text":"build it","at":1762880000,"answered":false}]}';

SavedPairing _pairing(int port) => SavedPairing(
      host: 'devbox',
      addr: '127.0.0.1:7322',
      serverKey: 'k4qDUOVAGX3xoOykwJQ2+Jc+kOuvNuCK+obw4QIrpMA=',
      session: 'pi',
      gatewayPort: port,
      deviceKeyPkcs8: Uint8List.fromList(List<int>.filled(32, 7)),
      devicePublicKey: 'ZmFrZQ==',
      clientId: 'client',
      deviceName: 'Pixel',
      pairedAt: DateTime.now(),
    );

Future<void> _until(bool Function() done, {int ms = 3000}) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (!done()) {
    if (DateTime.now().isAfter(end)) throw StateError('condition not met in ${ms}ms');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

bool _synced(AppController controller) => controller.state.synced.contains('w1:p1');

Future<(AppController, FakeGateway, FakeAtNative)> _live() async {
  final gw = await FakeGateway.start();
  final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
  final controller = AppController(
    native: native,
    pairStore: MemoryPairStore(_pairing(gw.port)),
    settingsStore: MemorySettingsStore(),
    syncPatience: const Duration(milliseconds: 300),
  );
  await controller.boot();
  // The fake link comes up 40 ms in, after the gateway did; that first
  // transition redials once. Start every test past it.
  await _until(() => controller.state.connection == Connection.live);
  await Future<void>.delayed(const Duration(milliseconds: 200));
  await _until(() => controller.state.connection == Connection.live && controller.state.hasFleet);
  return (controller, gw, native);
}

Future<void> _close(AppController controller, FakeGateway gw, FakeAtNative native) async {
  controller.dispose();
  native.dispose();
  await gw.stop();
}

void main() {
  test('the link coming up leaves exactly one gateway connection open', () async {
    final (controller, gw, native) = await _live();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(gw.open, 1);
    expect(gw.hellos, hasLength(gw.connections), reason: 'no attempt was orphaned half-way');
    await _close(controller, gw, native);
  });

  test('a chat syncs until its turns arrive', () async {
    final (controller, gw, native) = await _live();
    gw.turnsFor = (_) => _turns;
    controller.watch('w1:p1');
    expect(isSyncing(controller.state, 'w1:p1'), isTrue);
    await _until(() => _synced(controller));
    expect(controller.state.turns['w1:p1'], hasLength(1));
    await _close(controller, gw, native);
  });

  test('turns that never come: ask again, then redial once', () async {
    final (controller, gw, native) = await _live();
    final before = gw.connections;
    controller.watch('w1:p1');

    await _until(() => gw.received.whereType<Unwatch>().isNotEmpty);
    expect(gw.connections, before, reason: 'the first remedy is asking again on the same link');

    await _until(() => gw.connections == before + 1);
    gw.turnsFor = (_) => _turns;
    await _until(() => _synced(controller));

    await Future<void>.delayed(const Duration(milliseconds: 900));
    expect(gw.connections, before + 1, reason: 'synced again, so no more redials');
    await _close(controller, gw, native);
  });

  test('a pane that never answers costs one redial, not a loop', () async {
    final (controller, gw, native) = await _live();
    final before = gw.connections;
    controller.watch('w1:p1');
    await _until(() => gw.connections == before + 1);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    expect(gw.connections, before + 1);
    expect(isSyncing(controller.state, 'w1:p1'), isTrue, reason: 'still not current, and it says so');
    await _close(controller, gw, native);
  });

  test('coming back to the foreground asks for open chats again', () async {
    final (controller, gw, native) = await _live();
    gw.turnsFor = (_) => _turns;
    controller.watch('w1:p1');
    await _until(() => _synced(controller));

    controller.resumed();
    expect(isSyncing(controller.state, 'w1:p1'), isTrue);
    await _until(() => _synced(controller));
    expect(gw.received.whereType<Watch>(), hasLength(2));
    await _close(controller, gw, native);
  });
}
