import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:at_native/at_native.dart' show LinkState;
import 'package:flutter/foundation.dart';
import 'package:redil/app_controller.dart';
import 'package:redil/native/fake_at_native.dart';
import 'package:redil/notify/key.dart';
import 'package:redil/notify/registrar.dart';
import 'package:redil/pairing/pair_store.dart';
import 'package:redil/pairing/saved_pairing.dart';
import 'package:redil/proto/messages.dart';
import 'package:redil/state/app_state.dart';
import 'package:redil/state/canvas_acts.dart';
import 'package:redil/state/attach_files.dart';
import 'package:redil/state/media.dart';
import 'package:redil/state/preview_cache.dart';
import 'package:redil/state/settings.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_gateway.dart';
import 'support/push_token.dart';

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

SavedPairing _pairing(int port, {String host = 'devbox'}) => SavedPairing(
      host: host,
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
  PushTokenSource? pushTokens,
  NotificationKeyStore? notificationKeys,
  void Function(FakeGateway gateway)? prepare,
  PreviewCache? previewCache,
  Duration answerPatience = const Duration(seconds: 10),
}) async {
  final gw = await FakeGateway.start();
  prepare?.call(gw);
  final native = FakeAtNative(forwardTarget: ('127.0.0.1', gw.port));
  final controller = AppController(
    native: native,
    pairStore: MemoryPairStore(_pairing(gw.port)),
    settingsStore: MemorySettingsStore(),
    syncPatience: const Duration(milliseconds: 300),
    uploadPatience: uploadPatience,
    answerPatience: answerPatience,
    pushTokens: pushTokens ?? const NoPushTokens(),
    notificationKeys: notificationKeys,
    previewCache: previewCache,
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
  test('a stop and a tell-again are drawn once sent, and lapse with the host silent', () async {
    final (controller, gw, native) = await _live(answerPatience: const Duration(milliseconds: 300));
    controller.stop('w1:p1');
    expect(controller.tellLead('a'), isTrue);
    await _until(() => gw.received.whereType<StopMsg>().length == 1 && gw.received.whereType<TellLeadMsg>().length == 1);
    await _until(() => controller.state.mutations.isEmpty);
    await _close(controller, gw, native);
  });

  test('a stop or a tell-again that never left the phone draws nothing', () async {
    final (controller, gw, native) = await _live();
    await gw.stop();
    await _until(() => controller.state.connection != Connection.live);
    controller.stop('w1:p1');
    expect(controller.tellLead('a'), isFalse);
    expect(controller.state.mutations.of<StopSent>(), isEmpty);
    expect(controller.state.mutations.of<TellSent>(), isEmpty);
    controller.dispose();
    native.dispose();
  });

  group('decisions from the canvas (goal #8283)', () {
    test('sent now while devbox answers', () async {
      final (controller, gw, native) = await _live();
      expect(controller.decide(const GoalDecision(channel: 'nails', goal: '24', act: GoalAct.park)), isTrue);
      await _until(() => gw.received.whereType<GoalActMsg>().length == 1);
      expect(controller.state.mutations.of<GoalActing>().single.goal, '24');
      expect(controller.state.mutations.of<Held>(), isEmpty);
      await _close(controller, gw, native);
    });

    test('given while it is away, they wait and go in order when it is back', () async {
      final (controller, gw, native) = await _live();
      gw.away = true;
      await gw.dropConnections();
      await _until(() => controller.state.connection != Connection.live);

      expect(controller.decide(const GoalDecision(channel: 'nails', goal: '24', act: GoalAct.nudge)), isTrue);
      expect(controller.decide(const PaneDecision(pane: 'w1:p1', episode: 40, answer: AllowAnswer())), isTrue);
      // The shelf asks the controller itself, with no card.
      expect(controller.goalAct('nails', '19', GoalAct.putAway), isTrue);
      expect(controller.decide(const GoalDecision(channel: 'nails', goal: '20', act: GoalAct.reviewed)), isTrue);
      expect(controller.state.mutations.of<Held>(), hasLength(1));
      expect(controller.state.mutations.of<GoalActing>(), hasLength(3));
      expect(gw.received.whereType<GoalActMsg>(), isEmpty);

      gw.away = false;
      await _until(() => gw.received.whereType<GoalActMsg>().length == 3, ms: 8000);
      final went = [
        for (final msg in gw.received)
          if (msg is GoalActMsg) '${msg.act.json} ${msg.goal}' else if (msg is AnswerMsg) 'answer ${msg.pane}',
      ];
      expect(went, ['nudge 24', 'answer w1:p1', 'put_away 19', 'reviewed 20']);
      expect(controller.state.mutations.of<Held>(), isEmpty);
      expect(controller.state.mutations.of<GoalActing>().where((act) => act.unsent), isEmpty);
      expect(controller.state.sentBack?.sent, 4);
      expect(controller.state.sentBack?.stale, 0);
      await _close(controller, gw, native);
    });
  });

  test('what the phone watches updates again after the link drops and returns', () async {
    final (controller, gw, native) = await _live();
    controller
      ..watch('w1:p1')
      ..watchChannel('nails');
    gw.turnsFor = (_) => _turns;
    await _until(() => gw.received.whereType<WatchChannel>().isNotEmpty);
    final link = native.link!..emit(LinkState.reconnecting);
    gw.away = true;
    await gw.dropConnections();
    await _until(() => controller.state.connection != Connection.live);
    final watched = gw.received.whereType<WatchChannel>().length;
    gw.away = false;
    link.emit(LinkState.connected);
    await _until(() => controller.state.connection == Connection.live && _synced(controller));
    expect(gw.received.whereType<WatchChannel>().length, greaterThan(watched));
    await _close(controller, gw, native);
  });

  test('a link closed for good is opened again, and what it watched resumes', () async {
    final (controller, gw, native) = await _live();
    gw.turnsFor = (_) => _turns;
    controller
      ..watch('w1:p1')
      ..watchChannel('nails');
    await _until(() => _synced(controller) && gw.received.whereType<WatchChannel>().isNotEmpty);
    final dead = native.link!..emit(LinkState.closed);
    await gw.dropConnections();
    await _until(
      () => !identical(native.link, dead) && gw.received.whereType<WatchChannel>().length > 1,
      ms: 8000,
    );
    await _until(() => controller.state.connection == Connection.live && _synced(controller));
    await _close(controller, gw, native);
  });

  test('Retry wakes a link that is not connected, and leaves a connected one', () async {
    final (controller, gw, native) = await _live();
    final link = native.link!;
    controller.retry();
    expect(link.networkChanges, 0);
    link.emit(LinkState.reconnecting);
    controller.retry();
    expect(link.networkChanges, 1);
    await _close(controller, gw, native);
  });

  test('coming back wakes a reconnecting link once, and never a connected one', () async {
    final (controller, gw, native) = await _live();
    final link = native.link!;
    controller
      ..backgrounded()
      ..shown()
      ..resumed();
    expect(link.networkChanges, 0);
    link.emit(LinkState.reconnecting);
    controller
      ..backgrounded()
      ..shown()
      ..resumed();
    expect(link.networkChanges, 1);
    await _close(controller, gw, native);
  });

  test('resumed asks for nothing while the host is away', () async {
    final (controller, gw, native) = await _live();
    controller.watch('w1:p1');
    await _until(() => gw.received.whereType<Watch>().isNotEmpty);
    gw.away = true;
    await gw.dropConnections();
    await _until(() => controller.state.connection != Connection.live);
    final synced = controller.state.synced;
    controller.resumed();
    expect(controller.state.synced, synced);
    expect(gw.received.whereType<Unwatch>(), isEmpty);
    await _close(controller, gw, native);
  });

  test('a sync wait left behind never redials the link', () async {
    final (controller, gw, native) = await _live();
    controller
      ..watch('w1:p1')
      ..backgrounded();
    final connections = gw.connections;
    // Past both patiences: the resync and then the redial.
    await Future<void>.delayed(const Duration(milliseconds: 900));
    controller.shown();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(gw.connections, connections);
    expect(gw.received.whereType<Watch>(), hasLength(1));
    await _close(controller, gw, native);
  });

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

  test('a phone with a push token registers when the link comes up, with its kinds', () async {
    final tokens = FakePushToken('fcm-1');
    final (controller, gw, native) = await _live(
      pushTokens: tokens,
      notificationKeys: MemoryNotificationKeyStore(),
      prepare: (gw) => gw.registerFor = (register) => [_pushRegistered(register.request)],
    );

    await _until(() => controller.state.push is PushRegistered);
    final sent = gw.received.whereType<RegisterPushMsg>().last;
    expect(sent.push.token, 'fcm-1');
    expect(sent.push.platform, PushPlatform.android);
    expect(sent.push.kinds, NotifyKind.values);
    expect(base64Decode(sent.push.key), hasLength(32), reason: "the phone's own X25519 public half");
    await _close(controller, gw, native);
  });

  test('a Mac registers as a desktop and hands on the notes the host sends down the link', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const envelope = {'v': 1, 'epk': 'AAAA', 'nonce': 'BBBB', 'ct': 'CCCC'};
    final (controller, gw, native) = await _live(
      pushTokens: const LinkPushTokens(),
      notificationKeys: MemoryNotificationKeyStore(),
    );
    final pushed = <String>[];
    final sub = controller.pushedNotes.listen(pushed.add);
    gw.registerFor = (register) => [_pushRegistered(register.request), jsonEncode({'type': 'push', 'envelope': envelope})];
    await controller.setNotifyKind(NotifyKind.secrets, on: false);

    await _until(() => pushed.isNotEmpty);
    final sent = gw.received.whereType<RegisterPushMsg>().last.push;
    expect(sent.platform, PushPlatform.desktop);
    expect(sent.token, 'link');
    expect(jsonDecode(pushed.first), envelope);
    await sub.cancel();
    await _close(controller, gw, native);
  });

  test('turning a kind off tells the host again, with a new request', () async {
    final tokens = FakePushToken('fcm-1');
    final (controller, gw, native) = await _live(
      pushTokens: tokens,
      notificationKeys: MemoryNotificationKeyStore(),
      prepare: (gw) => gw.registerFor = (register) => [_pushRegistered(register.request)],
    );
    await _until(() => controller.state.push is PushRegistered);

    final first = gw.received.whereType<RegisterPushMsg>().last;
    await controller.setNotifyKind(NotifyKind.secrets, on: false);
    // The startup redial can register once more first; wait for the one that carries the change.
    bool withoutSecrets(RegisterPushMsg r) => !r.push.kinds.contains(NotifyKind.secrets);
    await _until(() => gw.received.whereType<RegisterPushMsg>().any(withoutSecrets));
    final second = gw.received.whereType<RegisterPushMsg>().firstWhere(withoutSecrets);
    expect(second.push.kinds, contains(NotifyKind.approvals));
    expect(second.request, isNot(first.request));
    await _close(controller, gw, native);
  });

  test('a host with no notifier reads as unsupported, not as a failure to retry', () async {
    final (controller, gw, native) = await _live(
      pushTokens: FakePushToken('fcm-1'),
      notificationKeys: MemoryNotificationKeyStore(),
      prepare: (gw) => gw.registerFor = (register) => [
        '{"type":"push_failed","request":${register.request},'
            '"reason":"this host does not send notifications yet"}',
      ],
    );
    await _until(() => controller.state.push is PushUnsupported);
    expect(controller.state.push, isA<PushUnsupported>());
    await _close(controller, gw, native);
  });

  test('an older host that cannot read register_push reads as unsupported too', () async {
    final (controller, gw, native) = await _live(
      pushTokens: FakePushToken('fcm-1'),
      notificationKeys: MemoryNotificationKeyStore(),
      prepare: (gw) => gw.registerFor = (_) => ['{"type":"refused","reason":"unreadable message"}'],
    );
    await _until(() => controller.state.push is PushUnsupported);
    await _close(controller, gw, native);
  });

  test('a registration the host refuses keeps its reason', () async {
    final (controller, gw, native) = await _live(
      pushTokens: FakePushToken('fcm-1'),
      notificationKeys: MemoryNotificationKeyStore(),
      prepare: (gw) => gw.registerFor = (register) => [
        '{"type":"push_failed","request":${register.request},"reason":"token expired"}',
      ],
    );
    await _until(() => controller.state.push is PushFailed);
    expect((controller.state.push as PushFailed).reason, 'token expired');
    await _close(controller, gw, native);
  });

  test('a token the OS rotates registers again', () async {
    final tokens = FakePushToken('fcm-1');
    final (controller, gw, native) = await _live(
      pushTokens: tokens,
      notificationKeys: MemoryNotificationKeyStore(),
      prepare: (gw) => gw.registerFor = (register) => [_pushRegistered(register.request)],
    );
    await _until(() => controller.state.push is PushRegistered);

    tokens.rotate('fcm-2');
    await _until(() => gw.received.whereType<RegisterPushMsg>().any((r) => r.push.token == 'fcm-2'));
    expect(gw.received.whereType<RegisterPushMsg>().last.push.token, 'fcm-2');
    await _close(controller, gw, native);
  });

  test('without a token, nothing is registered at all', () async {
    final (controller, gw, native) = await _live(notificationKeys: MemoryNotificationKeyStore());
    await controller.setNotifyKind(NotifyKind.failed, on: false);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(gw.received.whereType<RegisterPushMsg>(), isEmpty);
    expect(controller.state.push, isA<PushUnregistered>());
    await _close(controller, gw, native);
  });

  group('a phone paired with two hosts', () {
    Future<(AppController, FakeGateway, FakeGateway, FakeAtNative)> twoHosts() async {
      final here = await FakeGateway.start();
      final there = await FakeGateway.start();
      for (final gateway in [here, there]) {
        gateway.registerFor = (register) => [_pushRegistered(register.request)];
      }
      final native = FakeAtNative();
      final store = MemoryPairStore();
      await store.writeHosts([_pairing(here.port), _pairing(there.port, host: 'otherbox')]);
      final controller = AppController(
        native: native,
        pairStore: store,
        settingsStore: MemorySettingsStore(),
        pushTokens: FakePushToken('fcm-1'),
        notificationKeys: MemoryNotificationKeyStore(),
      );
      await controller.boot();
      return (controller, here, there, native);
    }

    test('registers with the host that is not open, over a link of its own', () async {
      final (controller, here, there, native) = await twoHosts();
      await _until(() => there.received.whereType<RegisterPushMsg>().isNotEmpty, ms: 6000);
      await _until(() => here.received.whereType<RegisterPushMsg>().isNotEmpty, ms: 6000);

      expect(there.received.whereType<RegisterPushMsg>().first.push.device, 'ZmFrZQ==');
      expect(controller.pairing!.host, 'devbox', reason: 'the open host did not change');
      controller.dispose();
      native.dispose();
      await here.stop();
      await there.stop();
    });

    test('a tapped note opens its own host, asking for its session first', () async {
      final (controller, here, there, native) = await twoHosts();
      await _until(() => controller.state.connection == Connection.live);

      expect(await controller.showNoteOrigin(host: 'otherbox', session: 'at-work'), isTrue);
      await _until(() => there.hellos.isNotEmpty && controller.pairing!.host == 'otherbox', ms: 6000);

      expect(there.hellos.last.session, 'at-work');
      controller.dispose();
      native.dispose();
      await here.stop();
      await there.stop();
    });

    test('a tap that launched the app is read once the paired hosts are loaded', () async {
      final here = await FakeGateway.start();
      final native = FakeAtNative();
      final store = MemoryPairStore();
      await store.writeHosts([_pairing(here.port)]);
      final controller = AppController(
        native: native,
        pairStore: store,
        settingsStore: MemorySettingsStore(),
        pushTokens: FakePushToken('fcm-1'),
        notificationKeys: MemoryNotificationKeyStore(),
      );
      final booting = controller.boot();

      expect(await controller.showNoteOrigin(host: 'devbox', session: 'pi'), isTrue);
      await booting;
      controller.dispose();
      native.dispose();
      await here.stop();
    });

    test('a note from a host it left opens nothing', () async {
      final (controller, here, there, native) = await twoHosts();

      expect(await controller.showNoteOrigin(host: 'gone', session: 'pi'), isFalse);
      expect(controller.pairing!.host, 'devbox');
      controller.dispose();
      native.dispose();
      await here.stop();
      await there.stop();
    });
  });
  group('previews the host sends', () {
    final id = 'ab' * 32;
    final jpeg = Uint8List.fromList(List.generate(10, (i) => i + 1));

    String chunk(String id, int offset, List<int> bytes, {bool last = false, int? seconds}) =>
        '{"type":"preview","id":"$id","width":1600,"height":900,${seconds == null ? '' : '"seconds":$seconds,'}'
        '"offset":$offset,"data":"${base64Encode(bytes)}","last":$last}';

    setUp(mediaPreviews.clear);

    test('a row that shows an id with no preview asks the host once, and the chunks make the picture', () async {
      final (controller, gw, native) = await _live();
      gw.previewFor = (fetch) => [
            chunk(fetch.id, 0, jpeg.sublist(0, 4), seconds: 12),
            chunk(fetch.id, 4, jpeg.sublist(4), last: true, seconds: 12),
          ];
      mediaPreviews.want([id]);
      mediaPreviews.want([id]);
      await _until(() => mediaPreviews[id] != null);
      final preview = mediaPreviews[id]!;
      expect(preview.bytes, jpeg);
      expect((preview.width, preview.height, preview.seconds), (1600, 900, 12));
      expect(gw.received.whereType<FetchPreview>().map((f) => f.id), [id], reason: 'asked once');
      await _close(controller, gw, native);
    });

    test('preview_failed keeps the tile plain and is not retried on that connection', () async {
      final (controller, gw, native) = await _live();
      gw.previewFor = (fetch) => ['{"type":"preview_failed","id":"${fetch.id}","reason":"the host does not know this file"}'];
      mediaPreviews.want([id]);
      await _until(() => gw.received.whereType<FetchPreview>().isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      mediaPreviews.want([id]);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(mediaPreviews[id], isNull);
      expect(gw.received.whereType<FetchPreview>(), hasLength(1));
      await _close(controller, gw, native);
    });

    test('a chunk that does not follow the last is dropped and the id is not asked again', () async {
      final (controller, gw, native) = await _live();
      gw.previewFor = (fetch) => [chunk(fetch.id, 0, jpeg.sublist(0, 4)), chunk(fetch.id, 6, jpeg.sublist(6), last: true)];
      mediaPreviews.want([id]);
      await _until(() => gw.received.whereType<FetchPreview>().isNotEmpty);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(mediaPreviews[id], isNull);
      await _close(controller, gw, native);
    });

    test('the disk answers before the host, and what the host sends is kept', () async {
      final cache = _MemoryPreviews({'cd' * 32: MediaPreview(bytes: jpeg, width: 40, height: 30)});
      final (controller, gw, native) = await _live(previewCache: cache);
      gw.previewFor = (fetch) => [chunk(fetch.id, 0, jpeg, last: true)];
      mediaPreviews.want(['cd' * 32]);
      await _until(() => mediaPreviews['cd' * 32] != null);
      expect(mediaPreviews['cd' * 32]!.width, 40);
      expect(gw.received.whereType<FetchPreview>(), isEmpty, reason: 'a restart does not refetch');

      mediaPreviews.want([id]);
      await _until(() => cache.kept.containsKey(id));
      expect(gw.received.whereType<FetchPreview>().map((f) => f.id), [id]);
      expect(cache.kept[id]!.bytes, jpeg);
      await _close(controller, gw, native);
    });

    test('a row still waiting asks again on the next connection', () async {
      final (controller, gw, native) = await _live();
      mediaPreviews.want([id]);
      await _until(() => gw.received.whereType<FetchPreview>().length == 1);
      await gw.dropConnections();
      await _until(() => gw.received.whereType<FetchPreview>().length == 2, ms: 8000);
      await _close(controller, gw, native);
    });

    test('sent media previews are written to disk so a restart renders them without asking the host', () async {
      final cache = _MemoryPreviews({});
      final (controller, gw, native) = await _live(previewCache: cache);
      gw.uploadFor = (chunk) => [_received(chunk)];
      final photoBytes = Uint8List.fromList(List.generate(64, (i) => i + 1));
      final photo = Attachment(
        id: 'ef' * 32,
        ext: 'jpg',
        kind: MediaKind.photo,
        size: photoBytes.length,
        read: () async => photoBytes,
        preview: MediaPreview(bytes: jpeg, width: 800, height: 600),
      );
      expect(controller.sendMedia('w1:p1', 'look', [photo]), isTrue);
      await _until(() => cache.kept.containsKey(photo.id));
      expect(cache.kept[photo.id]!.bytes, jpeg);

      // Simulate an app restart: clear in-memory previews and ask for the sent id.
      mediaPreviews.clear();
      mediaPreviews.want([photo.id]);
      await _until(() => mediaPreviews[photo.id] != null);
      expect(mediaPreviews[photo.id]!.bytes, jpeg);
      expect(gw.received.whereType<FetchPreview>(), isEmpty, reason: 'disk cache answers sent media after restart');
      await _close(controller, gw, native);
    });

    test('a preview that failed on one connection retries once a new connection comes up', () async {
      final (controller, gw, native) = await _live();
      var fail = true;
      gw.previewFor = (fetch) => fail
          ? ['{"type":"preview_failed","id":"${fetch.id}","reason":"the host does not know this file"}']
          : [chunk(fetch.id, 0, jpeg, last: true)];
      mediaPreviews.want([id]);
      await _until(() => gw.received.whereType<FetchPreview>().length == 1);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(mediaPreviews[id], isNull);

      fail = false;
      await gw.dropConnections();
      await _until(() => mediaPreviews[id] != null, ms: 8000);
      expect(mediaPreviews[id]!.bytes, jpeg);
      await _close(controller, gw, native);
    });

    test('image-only prompt applies, settles on queued or stored turn, and rolls back on failure', () async {
      final (controller, gw, native) = await _live();
      gw.uploadFor = (chunk) => [_received(chunk)];
      final photo = _photo(8);

      expect(controller.sendMedia('w1:p1', '', [photo]), isTrue);
      expect(controller.state.pending['w1:p1'], hasLength(1));
      expect(controller.state.pending['w1:p1']!.single.text, isEmpty);
      expect(controller.state.pending['w1:p1']!.single.media, [photo]);

      await _until(() => gw.received.whereType<SendMsg>().length == 1);
      final sent = gw.received.whereType<SendMsg>().single;
      expect(sent.text, isEmpty);
      expect(sent.media, [photo.name]);

      // Settles when a queued turn arrives with the same media and empty text.
      gw.push(
        '{"type":"turns","pane":"w1:p1","from":0,"turns":['
        '{"kind":"you","text":"","answered":false,"queued":true,"media":[{"id":"${photo.id}","kind":"photo"}]}'
        ']}',
      );
      await _until(() => controller.state.pending['w1:p1'] == null);

      // Rolls back via deletePrompt on SendFailedMsg.
      expect(controller.sendMedia('w1:p1', '', [photo]), isTrue);
      await _until(() => gw.received.whereType<SendMsg>().length == 2);
      final req = gw.received.whereType<SendMsg>().last.request;
      gw.push('{"type":"send_failed","pane":"w1:p1","request":$req,"reason":"no enter"}');
      await _until(() => controller.state.pending['w1:p1']?.single.delivery == Delivery.failed);
      controller.deletePrompt(controller.state.pending['w1:p1']!.single);
      expect(controller.state.pending['w1:p1'], isNull);

      await _close(controller, gw, native);
    });

    test('image-only goal post applies, settles when unacked in log, and rolls back on failure', () async {
      final (controller, gw, native) = await _live();
      gw.uploadFor = (chunk) => [_received(chunk)];
      final photo = _photo(12);

      expect(controller.post('nails', '', thread: '23', media: [photo]), isTrue);
      expect(controller.state.pendingPosts('nails'), hasLength(1));
      expect(controller.state.pendingPosts('nails').single.text, isEmpty);
      expect(controller.state.pendingPosts('nails').single.media, [photo]);

      await _until(() => gw.received.whereType<PostMsg>().length == 1);
      final postMsg = gw.received.whereType<PostMsg>().single;
      expect(postMsg.text, isEmpty);
      expect(postMsg.media, [photo.name]);

      // Drop link before Posted arrives so the mutation becomes unconfirmed,
      // then settle from the channel log carrying the image-only message.
      await gw.dropConnections();
      await _until(
        () => controller.state.pendingPosts('nails').single.delivery == Delivery.unconfirmed,
        ms: 8000,
      );
      await _until(() => controller.state.connection == Connection.live, ms: 8000);

      final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      gw.push(
        '{"type":"channel","channel":"nails","from":0,"start":0,"entries":['
        '{"kind":"message","id":"99","by":{"kind":"you"},"at":$now,"text":"","thread":"23","media":[{"id":"${photo.id}","kind":"photo"}]}'
        ']}',
      );
      await _until(() => controller.state.pendingPosts('nails').isEmpty);

      // Rolls back on PostFailedMsg + deletePost.
      expect(controller.post('nails', '', thread: '23', media: [photo]), isTrue);
      await _until(() => gw.received.whereType<PostMsg>().length == 2);
      final req = gw.received.whereType<PostMsg>().last.request;
      gw.push('{"type":"post_failed","request":$req,"reason":"rejected"}');
      await _until(() => controller.state.pendingPosts('nails').single.delivery == Delivery.failed);
      controller.deletePost(controller.state.pendingPosts('nails').single);
      expect(controller.state.pendingPosts('nails'), isEmpty);

      await _close(controller, gw, native);
    });

    test('reconnected during an in-flight disk read does not duplicate FetchPreview or corrupt chunks', () async {
      final gate = Completer<MediaPreview?>();
      var reads = 0;
      final cache = _MemoryPreviews({}, onRead: (_) {
        reads++;
        return gate.future;
      });
      final (controller, gw, native) = await _live(previewCache: cache);
      gw.previewFor = (fetch) => [
            chunk(fetch.id, 0, jpeg.sublist(0, 4)),
            chunk(fetch.id, 4, jpeg.sublist(4, 8)),
            chunk(fetch.id, 8, jpeg.sublist(8), last: true),
          ];

      mediaPreviews.want([id]);
      expect(reads, 1);

      mediaPreviews.reconnected();
      expect(reads, 1, reason: 'in-flight disk read is deduplicated across reconnect');
      expect(gw.received.whereType<FetchPreview>(), isEmpty);

      gate.complete(null);
      await _until(() => mediaPreviews[id] != null);
      expect(mediaPreviews[id]!.bytes, jpeg);
      expect(gw.received.whereType<FetchPreview>().where((f) => f.id == id), hasLength(1));
      await _close(controller, gw, native);
    });

    test('a disk read finishing after mediaPreviews already has the id does not send FetchPreview', () async {
      final gate = Completer<MediaPreview?>();
      final cache = _MemoryPreviews({}, onRead: (_) => gate.future);
      final (controller, gw, native) = await _live(previewCache: cache);

      mediaPreviews.want([id]);
      final existing = MediaPreview(bytes: jpeg, width: 160, height: 120);
      mediaPreviews[id] = existing;
      gate.complete(null);
      await Future<void>.delayed(const Duration(milliseconds: 50));

      expect(gw.received.whereType<FetchPreview>(), isEmpty);
      expect(mediaPreviews[id], same(existing));
      await _close(controller, gw, native);
    });

    test('a duplicate PreviewMsg stream mid-stream or after completion does not corrupt the preview', () async {
      final (controller, gw, native) = await _live();
      gw.previewFor = (fetch) => [
            chunk(fetch.id, 0, jpeg.sublist(0, 4)),
            chunk(fetch.id, 0, jpeg.sublist(0, 4)),
            chunk(fetch.id, 4, jpeg.sublist(4, 8)),
            chunk(fetch.id, 4, jpeg.sublist(4, 8)),
            chunk(fetch.id, 8, jpeg.sublist(8), last: true),
            chunk(fetch.id, 8, jpeg.sublist(8), last: true),
            chunk(fetch.id, 0, jpeg.sublist(0, 2), last: true),
          ];

      mediaPreviews.want([id]);
      await _until(() => mediaPreviews[id] != null);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(mediaPreviews[id]!.bytes, jpeg);
      await _close(controller, gw, native);
    });
  });
}

String _pushRegistered(int request) => '{"type":"push_registered","request":$request}';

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

final class _MemoryPreviews implements PreviewCache {
  _MemoryPreviews(this.kept, {this.onRead});

  final Map<String, MediaPreview> kept;
  final Future<MediaPreview?> Function(String id)? onRead;

  @override
  Future<MediaPreview?> read(String id) async => onRead != null ? onRead!(id) : kept[id];

  @override
  Future<void> write(String id, MediaPreview preview) async => kept[id] = preview;

  @override
  Future<Map<String, PreviewSize>> sizes() async =>
      {for (final MapEntry(:key, :value) in kept.entries) key: (width: value.width, height: value.height)};
}
