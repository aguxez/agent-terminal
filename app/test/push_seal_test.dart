/// The seal construction, from the phone's side: what the host makes must open
/// here, and anything altered must not.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:agent_terminal/notify/key.dart';
import 'package:agent_terminal/notify/seal.dart';
import 'package:agent_terminal/proto/json.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/sealed.dart';

/// JSON with its keys sorted, so two notes compare by content, not by order.
String _canonical(Object? value) => jsonEncode(_sort(value));

Object? _sort(Object? value) => switch (value) {
      final Map<String, Object?> m => {
          for (final key in m.keys.toList()..sort()) key: _sort(m[key]),
        },
      final List<Object?> l => [for (final item in l) _sort(item)],
      _ => value,
    };

void main() {
  test('a sealed approval opens as the note the host sealed', () async {
    final phone = await newNotificationKeyPair();
    final original = askedNoteJson();
    final opened = await openPushNote(await sealNote(original, phone), phone);
    final asked = opened as AskedNote;
    expect(asked.host, 'devbox');
    expect(asked.agent, 'claude 01');
    expect(asked.place, 'screens › tab 1');
    expect(asked.question.episode, 40);
    expect(asked.question.text, 'Run this command?');
    expect(_canonical(opened.toJson()), _canonical(original));
  });

  test('a sealed resolution opens as well', () async {
    final phone = await newNotificationKeyPair();
    final opened = await openPushNote(await sealNote(resolvedNoteJson(), phone), phone);
    expect(opened, isA<ResolvedNote>());
    expect((opened as ResolvedNote).episode, 40);
  });

  test('a note sealed to a low-order epk does not open', () async {
    final phone = await newNotificationKeyPair();
    // epk = 0x00…00 makes X25519 return an all-zero secret, so anyone can
    // derive the key without the phone's half: the phone must refuse it.
    final epk = Uint8List(32);
    final attackerKey = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: SecretKey(Uint8List(32)),
      nonce: [...epk, ...phone.publicKey],
      info: utf8.encode(pushInfo),
    );
    final nonce = Uint8List.fromList(List<int>.generate(12, (i) => i + 1));
    final box = await Chacha20.poly1305Aead().encrypt(
      utf8.encode(jsonEncode(askedNoteJson())),
      secretKey: attackerKey,
      nonce: nonce,
      aad: utf8.encode(pushInfo),
    );
    final forged = jsonEncode({
      'v': pushVersion,
      'epk': base64Encode(epk),
      'nonce': base64Encode(nonce),
      'ct': base64Encode([...box.cipherText, ...box.mac.bytes]),
    });
    await expectLater(
      openPushNote(forged, phone),
      throwsA(isA<PushSealError>().having((e) => e.kind, 'kind', PushSealErrorKind.authentication)),
    );
  });

  test('a note for another phone does not open', () async {
    final mine = await newNotificationKeyPair();
    final theirs = await newNotificationKeyPair();
    final envelope = await sealNote(askedNoteJson(), theirs);
    await expectLater(
      openPushNote(envelope, mine),
      throwsA(isA<PushSealError>().having((e) => e.kind, 'kind', PushSealErrorKind.authentication)),
    );
  });

  test('a note altered on the way does not open', () async {
    final phone = await newNotificationKeyPair();
    final clean = jsonObject(await sealNote(askedNoteJson(), phone));
    final sealed = base64Decode(jsonStr(clean, 'ct'));
    sealed[0] ^= 0x01;
    final envelope = jsonEncode({...clean, 'ct': base64Encode(sealed)});
    await expectLater(
      openPushNote(envelope, phone),
      throwsA(isA<PushSealError>().having((e) => e.kind, 'kind', PushSealErrorKind.authentication)),
    );
  });

  test('a version this build does not speak is refused before anything else', () async {
    final phone = await newNotificationKeyPair();
    final envelope = jsonEncode({...jsonObject(await sealNote(askedNoteJson(), phone)), 'v': pushVersion + 1});
    await expectLater(
      openPushNote(envelope, phone),
      throwsA(isA<PushSealError>().having((e) => e.kind, 'kind', PushSealErrorKind.version)),
    );
  });

  test('wrong lengths and bad JSON are refused, not guessed at', () async {
    final phone = await newNotificationKeyPair();
    final clean = jsonObject(await sealNote(askedNoteJson(), phone));
    Future<void> expectKind(String envelope, PushSealErrorKind kind) => expectLater(
          openPushNote(envelope, phone),
          throwsA(isA<PushSealError>().having((e) => e.kind, 'kind', kind)),
        );

    await expectKind('not json at all', PushSealErrorKind.malformed);
    await expectKind(jsonEncode({'v': pushVersion, 'epk': 'AAAA', 'nonce': '', 'ct': ''}),
        PushSealErrorKind.length);
    await expectKind(
      jsonEncode({...clean, 'epk': base64Encode(Uint8List(31))}),
      PushSealErrorKind.length,
    );
    await expectKind(
      jsonEncode({...clean, 'nonce': base64Encode(Uint8List(11))}),
      PushSealErrorKind.length,
    );
    await expectKind(jsonEncode({...clean, 'ct': base64Encode(Uint8List(15))}), PushSealErrorKind.length);
    await expectKind(jsonEncode({...clean, 'ct': 'not base64!'}), PushSealErrorKind.malformed);
  });

  test('the host agent\'s own envelope opens (fixtures/push/sealed.json)', () async {
    final file = File('../fixtures/push/sealed.json');
    if (!file.existsSync()) {
      markTestSkipped(
        'no fixtures/push/sealed.json yet: the host branch `notify-host` writes it. '
        'Run this file again once the two branches are merged.',
      );
      return;
    }
    final fixture = jsonObject(file.readAsStringSync());
    final phone = NotificationKeyPair(
      privateKey: Uint8List.fromList(base64Decode(jsonStr(fixture, 'phone_private'))),
      publicKey: Uint8List.fromList(base64Decode(jsonStr(fixture, 'phone_public'))),
    );
    final opened = await openPushNote(jsonEncode(fixture['envelope']), phone);
    expect(_canonical(opened.toJson()), _canonical(jsonMap(fixture, 'note')));
  });
}
