import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agent_terminal/app_controller.dart';
import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/pairing/pair_store.dart';
import 'package:agent_terminal/pairing/saved_pairing.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:agent_terminal/state/app_state.dart';
import 'package:agent_terminal/state/attach_files.dart';
import 'package:agent_terminal/state/media.dart';
import 'package:agent_terminal/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_gateway.dart';

const _turns =
    r'{"type":"turns","pane":"w1:p1","from":0,"turns":[{"kind":"you","text":"build it","at":1762880000,"answered":false}]}';

/// The fleet after a start: w1 gains a fourth tab, a resting hermes.
const _fleetWithNewPane = '{"type":"fleet","revision":9,"workspaces":[{"id":"w1","label":"datfit",'
    '"repo":"datfit","linked_worktree":false,"path":"/home/u/src/datfit","panes":['
    '{"id":"w1:p1","tab":1,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"blocked",'
    '"completion_seq":12,"state_change_seq":40},"title":"Fix the build",'
    '"size":{"cols":120,"rows":40},"seen":false},'
    '{"id":"w1:p4","tab":4,"kind":{"kind":"agent","harness":{"name":"hermes"},"status":"idle",'
    '"completion_seq":0,"state_change_seq":0},"title":"","size":null,"seen":false}]}]}';

String _started(int request) => '{"type":"started","request":$request,"pane":"w1:p4"}';

String _startFailed(int request, String reason) =>
    '{"type":"start_failed","request":$request,"reason":"$reason"}';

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

Future<(AppController, FakeGateway, FakeAtNative)> _live({
  Duration uploadPatience = const Duration(seconds: 30),
}) async {
  final gw = await FakeGateway.start();
  final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
  final controller = AppController(
    native: native,
    pairStore: MemoryPairStore(_pairing(gw.port)),
    settingsStore: MemorySettingsStore(),
    syncPatience: const Duration(milliseconds: 300),
    uploadPatience: uploadPatience,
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

  test('before the welcome, the pairing names the host and session', () async {
    final native = FakeAtNative(forwardTarget: ('127.0.0.1', 1));
    final controller = AppController(
      native: native,
      pairStore: MemoryPairStore(_pairing(1)),
      settingsStore: MemorySettingsStore(),
    );
    await controller.boot();
    expect(controller.state.host, 'devbox');
    expect(controller.state.session, 'pi');
    expect(controller.state.fleetKnown, isFalse);
    controller.dispose();
    native.dispose();
  });

  test('a channel open on two screens stays watched until the last one leaves', () async {
    final (controller, gw, native) = await _live();
    controller.watchChannel('nails');
    controller.watchChannel('nails');
    controller.unwatchChannel('nails');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(gw.received.whereType<UnwatchChannel>(), isEmpty, reason: 'the screen under it still shows the log');

    controller.unwatchChannel('nails');
    await _until(() => gw.received.whereType<UnwatchChannel>().length == 1);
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

  test('a start leaves the phone with a request id, one at a time', () async {
    final (controller, gw, native) = await _live();
    // No answer: the host is still booting the agent, as it does for seconds.
    expect(controller.startAgent('w1', controller.state.launchers.single), isTrue);
    await _until(() => gw.received.whereType<StartMsg>().isNotEmpty);
    final sent = gw.received.whereType<StartMsg>().single;
    expect(sent.workspace, 'w1');
    expect(sent.kind, 'hermes');
    expect(sent.request, greaterThan(0));
    expect(controller.state.starting?.request, sent.request);

    expect(controller.startAgent('w1', controller.state.launchers.single), isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(gw.received.whereType<StartMsg>(), hasLength(1));
    await _close(controller, gw, native);
  });

  test('the started answer names the pane the app opens', () async {
    final (controller, gw, native) = await _live();
    gw.startFor = (start) => [_fleetWithNewPane, _started(start.request)];

    controller.startAgent('w1', controller.state.launchers.single);
    await _until(() => controller.state.startedPane != null);
    expect(controller.state.starting, isNull);
    expect(controller.state.startFailure, isNull);
    expect(controller.state.paneById('w1:p4'), isNotNull, reason: 'the fleet came first');
    expect(controller.takeStartedPane(), 'w1:p4');
    expect(controller.takeStartedPane(), isNull, reason: 'the app opens it once');
    await _close(controller, gw, native);
  });

  test('a refused start keeps the host\'s reason for the menu', () async {
    final (controller, gw, native) = await _live();
    gw.startFor = (start) => [_startFailed(start.request, 'hermes did not start')];

    controller.startAgent('w1', controller.state.launchers.single);
    await _until(() => controller.state.startFailure != null);
    expect(controller.state.starting, isNull);
    expect(controller.state.startFailure?.kind, 'hermes');
    expect(controller.state.startFailure?.reason, 'hermes did not start');
    expect(controller.state.startedPane, isNull);
    await _close(controller, gw, native);
  });

  test('a start in flight fails when the link drops, and says why', () async {
    final (controller, gw, native) = await _live();
    controller.startAgent('w1', controller.state.launchers.single);
    controller.retry();
    expect(controller.state.starting, isNull);
    expect(controller.state.startFailure?.reason, 'the connection dropped');
    await _close(controller, gw, native);
  });

  test('media goes up in acknowledged chunks, then the message names it', () async {
    final (controller, gw, native) = await _live();
    gw.uploadFor = (chunk) => [_received(chunk)];
    final photo = _photo(uploadChunk * 2 + 100);

    expect(controller.sendMedia('w1:p1', 'look', [photo]), isTrue);
    expect(controller.state.pending['w1:p1']?.single.media.single.id, photo.id, reason: 'shown at once');
    await _until(() => gw.received.whereType<SendMsg>().isNotEmpty);

    final chunks = gw.received.whereType<UploadMsg>().toList();
    expect([for (final c in chunks) c.offset], [0, uploadChunk, uploadChunk * 2]);
    expect([for (final c in chunks) c.last], [false, false, true]);
    expect(chunks.every((c) => c.name == photo.name), isTrue);
    final send = gw.received.whereType<SendMsg>().single;
    expect(send.text, 'look');
    expect(send.media, [photo.name]);
    expect(gw.received.indexOf(send), greaterThan(gw.received.indexOf(chunks.last)));
    expect(controller.state.pending['w1:p1']?.single.uploaded, 1);
    expect(mediaPreviews[photo.id], same(photo.preview));
    await _close(controller, gw, native);
  });

  test('a file goes up like media, and the message names it as a file', () async {
    final (controller, gw, native) = await _live();
    gw.uploadFor = (chunk) => [_received(chunk)];
    final file = fileAttachment(name: 'crash.log', bytes: Uint8List.fromList(List.filled(300, 7)));

    expect(controller.sendMedia('w1:p1', 'look', [file]), isTrue);
    await _until(() => gw.received.whereType<SendMsg>().isNotEmpty);
    final send = gw.received.whereType<SendMsg>().single;
    expect(send.media, [file.name]);
    expect(send.files.map((f) => (f.upload, f.name)), [(file.name, 'crash.log')]);
    expect(send.toJson()['files'], [
      {'upload': file.name, 'name': 'crash.log'},
    ]);
    expect(mediaPreviews.containsKey(file.id), isFalse, reason: 'a file has no preview');
    await _close(controller, gw, native);
  });

  test('an empty file fails with its own copy, not the one for videos', () async {
    final (controller, gw, native) = await _live();
    controller.sendMedia('w1:p1', '', [fileAttachment(name: 'empty.txt', bytes: Uint8List(0))]);
    await _until(() => controller.state.pending['w1:p1']?.single.delivery == Delivery.failed);
    expect(controller.state.pending['w1:p1']?.single.reason, 'a file is empty');
    expect(gw.received.whereType<SendMsg>(), isEmpty);
    await _close(controller, gw, native);
  });

  test('a host that stops acknowledging holds the upload at four chunks, then the message is not sent',
      () async {
    final (controller, gw, native) = await _live(uploadPatience: const Duration(milliseconds: 400));
    controller.sendMedia('w1:p1', '', [_photo(uploadChunk * 6)]);
    await _until(() => gw.received.whereType<UploadMsg>().length == 4);
    await _until(() => controller.state.pending['w1:p1']?.single.delivery == Delivery.failed);
    expect(gw.received.whereType<UploadMsg>(), hasLength(4));
    expect(gw.received.whereType<SendMsg>(), isEmpty);
    await _close(controller, gw, native);
  });

  test('a send the host could not hand over marks that message not sent, with why', () async {
    final (controller, gw, native) = await _live();
    gw.uploadFor = (chunk) => [_received(chunk)];
    gw.sendFor = (send) => send.text == 'look'
        ? ['{"type":"send_failed","pane":"${send.pane}","request":${send.request},"reason":"the agent did not take Enter"}']
        : [];
    expect(controller.sendPrompt('w1:p1', 'first'), isTrue);
    controller.sendMedia('w1:p1', 'look', [_photo(100)]);
    await _until(() => controller.state.pending['w1:p1']?.last.delivery == Delivery.failed);
    final [first, look] = controller.state.pending['w1:p1']!;
    expect(first.delivery, Delivery.sending, reason: 'only the message the request named failed');
    expect(look.reason, 'the agent did not take Enter');
    final requests = [for (final s in gw.received.whereType<SendMsg>()) s.request];
    expect(requests.toSet(), hasLength(2), reason: 'each send carries its own request: $requests');
    await _close(controller, gw, native);
  });

  test('media that cannot be read marks the message not sent instead of sending forever', () async {
    final (controller, gw, native) = await _live();
    final gone = Attachment(
      id: 'ef' * 32,
      ext: 'mp4',
      kind: MediaKind.video,
      size: 10,
      read: () async => throw const FileSystemException('no such file'),
      preview: MediaPreview(bytes: Uint8List(0), width: 4, height: 3),
    );
    controller.sendMedia('w1:p1', 'clip', [gone]);
    await _until(() => controller.state.pending['w1:p1']?.single.delivery == Delivery.failed);
    expect(controller.state.pending['w1:p1']?.single.reason, contains('no such file'));
    expect(gw.received.whereType<SendMsg>(), isEmpty);
    await _close(controller, gw, native);
  });

  test('an upload the host drops marks the message not sent', () async {
    final (controller, gw, native) = await _live();
    gw.uploadFor = (chunk) => ['{"type":"upload_failed","name":"${chunk.name}","reason":"arrived damaged"}'];
    controller.sendMedia('w1:p1', 'look', [_photo(100)]);
    await _until(() => controller.state.pending['w1:p1']?.single.delivery == Delivery.failed);
    expect(gw.received.whereType<SendMsg>(), isEmpty);
    await _close(controller, gw, native);
  });
}

String _received(UploadMsg chunk) =>
    '{"type":"received","name":"${chunk.name}","bytes":${chunk.offset + base64Decode(chunk.data).length}}';

Attachment _photo(int size) {
  final bytes = Uint8List(size);
  final id = size.toRadixString(16).padLeft(64, '0');
  return Attachment(
    id: id,
    ext: 'jpg',
    kind: MediaKind.photo,
    size: size,
    read: () async => bytes,
    preview: MediaPreview(bytes: Uint8List(0), width: 4, height: 3),
  );
}
