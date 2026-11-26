/// Answering from the shade: every way it can fail leaves a line in the
/// notification, and a note from another host is never answered.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agent_terminal/native/fake_at_native.dart';
import 'package:agent_terminal/notify/actions.dart';
import 'package:agent_terminal/notify/background.dart';
import 'package:agent_terminal/pairing/pair_store.dart';
import 'package:agent_terminal/pairing/saved_pairing.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/notifications.dart';

/// A gateway on loopback, answering each line the phone writes.
Future<ServerSocket> _gateway(List<String> Function(String line) reply) async {
  final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  // The phone hangs up as soon as it has what it needs, so a late write loses
  // the race: it must fail in this zone, not in the test's.
  runZonedGuarded(
    () => server.listen((client) {
      void send(String line) => client.write('$line\n');
      client.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
        for (final answer in reply(line)) {
          send(answer);
        }
      }, onDone: client.destroy);
    }),
    (Object _, StackTrace _) {},
  );
  return server;
}

String _welcome() => jsonEncode(const Welcome(proto: 1, host: 'devbox', session: 'pi', mirrorArgv: []).toJson());
String _resolved({String pane = 'w1:p1', int episode = 40}) =>
    jsonEncode(ResolvedMsg(pane: pane, episode: episode).toJson());
String _refused(String reason) => jsonEncode(RefusedMsg(reason).toJson());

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

String _payload({String host = 'devbox', String session = 'pi', String pane = 'w1:p1', int episode = 40}) =>
    NotifyPayload(
      pane: pane,
      kind: NotifyKind.approvals,
      title: 'claude needs you',
      episode: episode,
      harness: 'claude',
      host: host,
      session: session,
    ).encode();

NotificationResponse _tap({
  required String actionId,
  String? input,
  String? payload,
  int? id,
}) =>
    NotificationResponse(
      notificationResponseType: NotificationResponseType.selectedNotificationAction,
      id: id ?? notificationIdFor('w1:p1', host: 'devbox', session: 'pi'),
      actionId: actionId,
      input: input,
      payload: payload ?? _payload(),
    );

void main() {
  late FakePoster poster;

  setUp(() => poster = FakePoster());

  test('an answered approval says so, and the note keeps its payload and group', () async {
    final heard = <String>[];
    final server = await _gateway((line) {
      heard.add(line);
      return line.contains('"hello"') ? [_welcome()] : [_resolved()];
    });
    addTearDown(server.close);

    final delivery = await answerFromNotification(
      _tap(actionId: 'allow'),
      native: FakeAtNative(connectDelay: const Duration(milliseconds: 5), forwardTarget: ('127.0.0.1', server.port)),
      store: MemoryPairStore(_pairing()),
      poster: poster,
    );

    expect(delivery!.delivered, isTrue);
    expect(delivery.resolved, isTrue);
    expect(heard.any((line) => line.contains('"answer"') && line.contains('"episode":40')), isTrue);
    final replaced = poster.replaced.single;
    expect(replaced.body, 'Sent "Allow". claude is working again.');
    expect(replaced.channelId, 'approvals');
    expect(replaced.title, 'claude needs you');
    expect(replaced.payload, _payload(), reason: 'a tap on the replaced note still opens the pane');
    expect(replaced.groupKey, groupKeyFor('devbox', 'pi'));
  });

  test('a reply with nothing typed says so rather than doing nothing', () async {
    final server = await _gateway((_) => []);
    addTearDown(server.close);

    final delivery = await answerFromNotification(
      _tap(actionId: 'reply', input: ''),
      store: MemoryPairStore(_pairing()),
      poster: poster,
    );

    expect(delivery, isNull);
    expect(poster.replaced.single.body, contains('in the app'));
    expect(poster.replaced.single.payload, _payload());
  });

  test('a phone with no pairing says so', () async {
    await answerFromNotification(_tap(actionId: 'allow'), store: MemoryPairStore(), poster: poster);

    expect(poster.replaced.single.body, contains('not paired'));
  });

  test('a note from a host this phone is not paired with says so, and nothing is sent', () async {
    await answerFromNotification(
      _tap(actionId: 'allow', payload: _payload(host: 'otherbox')),
      store: MemoryPairStore(_pairing()),
      poster: poster,
    );

    expect(poster.replaced.single.body, contains('otherbox'));
    expect(poster.replaced.single.body, contains('not paired'));
  });

  test('a phone paired with two hosts answers a note on the host it came from, in its session', () async {
    final heard = <String, List<String>>{'devbox': [], 'otherbox': []};
    Future<ServerSocket> gateway(String name) => _gateway((line) {
          heard[name]!.add(line);
          return line.contains('"hello"') ? [_welcome()] : [_resolved()];
        });
    final devbox = await gateway('devbox');
    final otherbox = await gateway('otherbox');
    addTearDown(devbox.close);
    addTearDown(otherbox.close);
    final hosts = MemoryPairStore()
      ..writeHosts([
        _pairing(gatewayPort: devbox.port),
        _pairing(host: 'otherbox', gatewayPort: otherbox.port),
      ]);

    final delivery = await answerFromNotification(
      _tap(actionId: 'allow', payload: _payload(host: 'otherbox', session: 'at-work')),
      native: FakeAtNative(connectDelay: const Duration(milliseconds: 5)),
      store: hosts,
      poster: poster,
    );

    expect(delivery!.delivered, isTrue);
    expect(heard['devbox'], isEmpty, reason: 'the first paired host heard nothing');
    expect(heard['otherbox']!.any((line) => line.contains('"hello"') && line.contains('"session":"at-work"')), isTrue,
        reason: 'the note\'s session is the one asked for');
    expect(heard['otherbox']!.any((line) => line.contains('"answer"') && line.contains('"episode":40')), isTrue);
  });

  test('a connection the host refuses says why', () async {
    final server = await _gateway((line) => line.contains('"hello"') ? [_refused('proto 2 only')] : []);
    addTearDown(server.close);

    final delivery = await answerFromNotification(
      _tap(actionId: 'allow'),
      native: FakeAtNative(connectDelay: const Duration(milliseconds: 5), forwardTarget: ('127.0.0.1', server.port)),
      store: MemoryPairStore(_pairing()),
      poster: poster,
    );

    expect(delivery!.delivered, isFalse);
    expect(delivery.refusedConnection, 'proto 2 only');
    expect(poster.replaced.single.body, contains('proto 2 only'));
  });

  test('an answer the host turns down says the agent moved on', () async {
    final server = await _gateway((line) {
      if (line.contains('"hello"')) return [_welcome()];
      return [_refused('question already answered')];
    });
    addTearDown(server.close);

    final delivery = await answerFromNotification(
      _tap(actionId: 'allow'),
      native: FakeAtNative(connectDelay: const Duration(milliseconds: 5), forwardTarget: ('127.0.0.1', server.port)),
      store: MemoryPairStore(_pairing()),
      poster: poster,
    );

    expect(delivery!.refused, isTrue);
    expect(delivery.refusedConnection, isNull, reason: 'the refusal came after the answer');
    expect(poster.replaced.single.body, 'claude is not waiting on this any more.');
  });

  test('an answer that never reaches the host says so', () async {
    // Nothing listens on the forward's target: the socket never connects.
    final dead = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final port = dead.port;
    await dead.close();

    final delivery = await answerFromNotification(
      _tap(actionId: 'allow'),
      native: FakeAtNative(
        connectDelay: const Duration(milliseconds: 5),
        forwardTarget: ('127.0.0.1', port),
      ),
      store: MemoryPairStore(_pairing()),
      poster: poster,
    );

    expect(delivery!.delivered, isFalse);
    expect(poster.replaced.single.body, "Couldn't reach devbox. Tap to answer in the app.");
  });

  group("a channel hold's buttons (goal #1488 redraw)", () {
    String holdPayload() => NotifyPayload(
          pane: holdSubject('nails', '6'),
          kind: NotifyKind.holds,
          title: 'hermes needs you',
          harness: 'hermes',
          agent: 'hermes-8',
          host: 'devbox',
          session: 'pi',
          subtitle: 'hermes-8 · nails › #6',
          channel: 'nails',
          task: '6',
        ).encode();

    Future<(AnswerDelivery?, List<String>)> tapHold(String actionId, {String? input, required String Function(String line) answer}) async {
      final heard = <String>[];
      final server = await _gateway((line) {
        heard.add(line);
        return line.contains('"hello"') ? [_welcome()] : [answer(line)];
      });
      addTearDown(server.close);
      final delivery = await answerFromNotification(
        _tap(actionId: actionId, input: input, payload: holdPayload(), id: notificationIdFor(holdSubject('nails', '6'), host: 'devbox', session: 'pi')),
        native: FakeAtNative(connectDelay: const Duration(milliseconds: 5), forwardTarget: ('127.0.0.1', server.port)),
        store: MemoryPairStore(_pairing()),
        poster: poster,
      );
      return (delivery, heard);
    }

    test("Reply posts to the task's thread and lifts the hold, then says so over the agent's line", () async {
      final (delivery, heard) = await tapHold('reply', input: 'behind a flag', answer: (_) => '{"type":"posted","request":1,"id":"m9"}');
      expect(delivery!.delivered, isTrue);
      final post = jsonDecode(heard.firstWhere((line) => line.contains('"post"'))) as Map<String, Object?>;
      expect((post['channel'], post['thread'], post['text'], post['resume']), ('nails', '6', 'behind a flag', true));
      final replaced = poster.replaced.single;
      expect(replaced.body, 'hermes-8 · nails › #6\nSent your reply. hermes is working again.');
      expect(replaced.sent, isTrue, reason: 'the tile greys once it is answered (AL frame 2)');
      expect(replaced.channelId, 'holds');
    });

    test('Resume lifts the hold with no words', () async {
      final (delivery, heard) = await tapHold('resume', answer: (_) => '{"type":"resumed","request":1}');
      expect(delivery!.delivered, isTrue);
      expect(heard.any((line) => line.contains('"resume"') && line.contains('"task":"6"') && !line.contains('"post"')), isTrue);
      expect(poster.replaced.single.body, 'hermes-8 · nails › #6\nSent "Resume". hermes is working again.');
    });

    test("the board turning it down says so in the board's words", () async {
      final (delivery, _) = await tapHold('resume', answer: (_) => '{"type":"resume_failed","request":1,"reason":"#6 is not on hold"}');
      expect(delivery!.delivered, isFalse);
      expect(poster.replaced.single.body, 'hermes-8 · nails › #6\ndevbox would not take the answer: #6 is not on hold');
      expect(poster.replaced.single.sent, isFalse);
    });
  });
}
