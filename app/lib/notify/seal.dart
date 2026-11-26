/// Opens the sealed note a push carried (decision AL). Google and Apple only
/// ever carry the ciphertext: the host seals each note to this phone's
/// notification key, and the app opens it here, in the app or in the
/// notification extension.
///
/// The construction is `PushEnvelope` in `at-proto`, and both ends must match
/// it byte for byte:
///   shared = X25519(host ephemeral, phone public)
///   key    = HKDF-SHA256(ikm: shared, salt: epk ‖ phone public, info: pushInfo, 32)
///   box    = ChaCha20-Poly1305(key, nonce, aad: pushInfo, plaintext: note JSON)
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../proto/json.dart';
import '../proto/messages.dart';
import 'key.dart';

enum PushSealErrorKind {
  /// Not JSON, or a field missing or of the wrong type.
  malformed,

  /// A version this build does not speak.
  version,

  /// `epk`, `nonce` or the phone's own half is not the length the construction
  /// fixes, or the ciphertext is shorter than its tag.
  length,

  /// The tag did not check out: a note for another phone, or one altered on
  /// the way.
  authentication,
}

final class PushSealError implements Exception {
  const PushSealError(this.kind, [this.detail]);

  final PushSealErrorKind kind;

  /// The parser's own words, when one had them.
  final String? detail;

  @override
  String toString() => 'PushSealError(${kind.name}${detail == null ? '' : ': $detail'})';
}

/// The note in [envelopeJson], or a [PushSealError]: never a partial note.
Future<PushNote> openPushNote(String envelopeJson, NotificationKeyPair keyPair) async {
  final PushEnvelope envelope;
  try {
    envelope = PushEnvelope.fromJson(jsonObject(envelopeJson));
  } on FormatException catch (error) {
    throw PushSealError(PushSealErrorKind.malformed, error.message);
  }
  if (envelope.v != pushVersion) {
    throw PushSealError(PushSealErrorKind.version, 'v ${envelope.v}');
  }
  final epk = _bytes(envelope.epk, 'epk');
  final nonce = _bytes(envelope.nonce, 'nonce');
  final sealed = _bytes(envelope.ct, 'ct');
  if (epk.length != 32) throw PushSealError(PushSealErrorKind.length, 'epk ${epk.length}');
  if (nonce.length != 12) throw PushSealError(PushSealErrorKind.length, 'nonce ${nonce.length}');
  if (keyPair.privateKey.length != 32 || keyPair.publicKey.length != 32) {
    throw PushSealError(PushSealErrorKind.length, 'the phone key is not 32 bytes');
  }
  const tagLength = 16;
  if (sealed.length < tagLength) {
    throw PushSealError(PushSealErrorKind.length, 'ct ${sealed.length}');
  }

  final aad = utf8.encode(pushInfo);
  final shared = await X25519().sharedSecretKey(
    keyPair: SimpleKeyPairData(
      keyPair.privateKey,
      publicKey: SimplePublicKey(keyPair.publicKey, type: KeyPairType.x25519),
      type: KeyPairType.x25519,
    ),
    remotePublicKey: SimplePublicKey(epk, type: KeyPairType.x25519),
  );
  // A low-order `epk` (all zero bytes, say) makes X25519 return an all-zero
  // secret, which anyone can compute without the phone's key: refuse it before
  // any key is derived, as ring does on the host.
  if ((await shared.extractBytes()).every((byte) => byte == 0)) {
    throw const PushSealError(PushSealErrorKind.authentication, 'the shared secret is all zero');
  }
  final key = await Hkdf(hmac: Hmac.sha256(), outputLength: 32).deriveKey(
    secretKey: shared,
    nonce: [...epk, ...keyPair.publicKey],
    info: aad,
  );

  final List<int> clear;
  try {
    clear = await Chacha20.poly1305Aead().decrypt(
      SecretBox(
        Uint8List.sublistView(sealed, 0, sealed.length - tagLength),
        nonce: nonce,
        mac: Mac(Uint8List.sublistView(sealed, sealed.length - tagLength)),
      ),
      secretKey: key,
      aad: aad,
    );
  } on SecretBoxAuthenticationError {
    throw const PushSealError(PushSealErrorKind.authentication, 'the tag did not check out');
  }

  try {
    return PushNote.fromJson(jsonObject(utf8.decode(clear)));
  } on FormatException catch (error) {
    throw PushSealError(PushSealErrorKind.malformed, error.message);
  }
}

Uint8List _bytes(String b64, String field) {
  try {
    return base64Decode(b64);
  } on FormatException catch (error) {
    throw PushSealError(PushSealErrorKind.malformed, '$field: ${error.message}');
  }
}
