import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:agent_terminal/notify/key.dart';
import 'package:agent_terminal/proto/messages.dart';
import 'package:cryptography/cryptography.dart';

/// The host's half of the construction, written here from `at-proto`'s
/// `PushEnvelope` so the app is tested against a second implementation.
/// Tampering with [sealed] after it is made is how a bad envelope is built.
Future<String> sealNote(
  Map<String, Object?> note,
  NotificationKeyPair phone, {
  List<int>? sealed,
}) async {
  final ephemeral = await X25519().newKeyPair();
  final epk = (await ephemeral.extractPublicKey()).bytes;
  final shared = await X25519().sharedSecretKey(
    keyPair: ephemeral,
    remotePublicKey: SimplePublicKey(phone.publicKey, type: KeyPairType.x25519),
  );
  final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
    secretKey: shared,
    nonce: [...epk, ...phone.publicKey],
    info: utf8.encode(pushInfo),
  );
  final nonce = Uint8List.fromList(
    List<int>.generate(12, (_) => Random.secure().nextInt(256)),
  );
  final box = await Chacha20.poly1305Aead().encrypt(
    utf8.encode(jsonEncode(note)),
    secretKey: key,
    nonce: nonce,
    aad: utf8.encode(pushInfo),
  );
  return jsonEncode({
    'v': pushVersion,
    'epk': base64Encode(epk),
    'nonce': base64Encode(nonce),
    'ct': base64Encode(sealed ?? [...box.cipherText, ...box.mac.bytes]),
  });
}

/// An agent waiting on you, as the host seals it.
Map<String, Object?> askedNoteJson({
  String host = 'devbox',
  String session = 'pi',
  int? at,
  String pane = 'w1:p1',
  int episode = 40,
  String harness = 'claude',
  String agent = 'claude 01',
  String place = 'screens › tab 1',
  String text = 'Run this command?',
  Map<String, Object?> kind = const {'kind': 'approve', 'command': 'git push origin main'},
}) =>
    {
      'note': 'asked',
      'host': host,
      'session': session,
      'at': at ?? _now(),
      'harness': {'name': harness},
      'agent': agent,
      'place': place,
      'question': {'pane': pane, 'episode': episode, 'text': text, 'kind': kind},
    };

/// The episode was answered, or moved on.
Map<String, Object?> resolvedNoteJson({
  String host = 'devbox',
  String session = 'pi',
  String pane = 'w1:p1',
  int episode = 40,
  int? at,
}) =>
    {'note': 'resolved', 'host': host, 'session': session, 'at': at ?? _now(), 'pane': pane, 'episode': episode};

/// Now in Unix seconds, what a host seals a note with.
int _now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;
