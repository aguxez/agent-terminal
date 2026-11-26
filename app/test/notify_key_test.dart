/// The phone's notification key: one pair, kept, and the halves agree.
library;

import 'package:agent_terminal/notify/key.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a new pair is the 32 raw bytes the seal construction reads', () async {
    final pair = await newNotificationKeyPair();
    expect(pair.privateKey, hasLength(32));
    expect(pair.publicKey, hasLength(32));
    // The public half must be the one this private half derives, or the host
    // would seal to a key the app cannot open with.
    final derived = await X25519().newKeyPairFromSeed(pair.privateKey);
    expect((await derived.extractPublicKey()).bytes, pair.publicKey);
    expect(pair.publicKeyB64, isNotEmpty);
  });

  test('the store keeps one pair for the life of the phone', () async {
    final store = MemoryNotificationKeyStore();
    final first = await store.read();
    final again = await store.read();
    expect(again.privateKey, first.privateKey);
    expect(again.publicKeyB64, first.publicKeyB64);
  });
}
