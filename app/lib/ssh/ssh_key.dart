/// Ed25519 SSH key generation, OpenSSH formatting and SHA-256 fingerprints.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart' as crypto;
import 'package:dartssh2/dartssh2.dart';

/// A device SSH keypair stored on the phone.
final class SshKeyPair {
  const SshKeyPair({
    required this.privateKeyPem,
    required this.publicKeyOpenSsh,
    required this.fingerprint,
  });

  /// OpenSSH PEM-encoded private key (`-----BEGIN OPENSSH PRIVATE KEY-----`).
  final String privateKeyPem;

  /// Single-line `authorized_keys` entry (`ssh-ed25519 <base64> <comment>`).
  final String publicKeyOpenSsh;

  /// OpenSSH SHA-256 fingerprint (`SHA256:<base64-no-pad>`).
  final String fingerprint;
}

/// Generates a fresh Ed25519 SSH keypair for authenticating to a host.
Future<SshKeyPair> generateSshKeyPair({String comment = 'redil'}) async {
  final algorithm = crypto.Ed25519();
  final keyPair = await algorithm.newKeyPair();
  final seed = await keyPair.extractPrivateKeyBytes();
  final pub = await keyPair.extractPublicKey();
  final publicBytes = Uint8List.fromList(pub.bytes);
  // OpenSSH Ed25519 private keys store the 32-byte seed followed by the 32-byte public key.
  final privateBytes = Uint8List(64)
    ..setRange(0, 32, seed)
    ..setRange(32, 64, publicBytes);
  final openSsh = OpenSSHEd25519KeyPair(publicBytes, privateBytes, comment);
  return _describe(openSsh, pem: openSsh.toPem());
}

/// Parses an OpenSSH PEM private key and derives its public line and fingerprint.
///
/// Throws [FormatException] if [pem] is not a supported keypair.
SshKeyPair parseSshKeyPair(String pem, {String? passphrase}) {
  final List<SSHKeyPair> pairs;
  try {
    pairs = SSHKeyPair.fromPem(pem, passphrase);
  } on Object catch (error) {
    throw FormatException('Invalid SSH private key: $error');
  }
  if (pairs.isEmpty) {
    throw const FormatException('PEM contains no SSH keypair');
  }
  final first = pairs.first;
  if (first is OpenSSHKeyPair) {
    return _describe(first, pem: pem);
  }
  final pubBlob = first.toPublicKey().encode();
  final pubB64 = base64Encode(pubBlob);
  return SshKeyPair(
    privateKeyPem: pem,
    publicKeyOpenSsh: '${first.type} $pubB64',
    fingerprint: sshPublicKeyFingerprint(pubBlob),
  );
}

/// Computes the OpenSSH SHA-256 fingerprint (`SHA256:<base64-no-pad>`) of an
/// SSH wire-encoded public key blob.
String sshPublicKeyFingerprint(Uint8List publicKeyBlob) {
  final digest = sha256.convert(publicKeyBlob).bytes;
  final encoded = base64Encode(digest).replaceAll('=', '');
  return 'SHA256:$encoded';
}

/// Formats the host-key fingerprint bytes handed to `dartssh2`'s
/// `onVerifyHostKey` callback (`SHA256:<base64-no-pad>` UTF-8 bytes).
String formatHostKeyFingerprint(Uint8List bytes) =>
    utf8.decode(bytes, allowMalformed: true).trim();

SshKeyPair _describe(OpenSSHKeyPair pair, {required String pem}) {
  final pubBlob = pair.toPublicKey().encode();
  final pubB64 = base64Encode(pubBlob);
  final comment = pair.comment ?? '';
  final suffix = comment.isEmpty ? '' : ' $comment';
  return SshKeyPair(
    privateKeyPem: pem,
    publicKeyOpenSsh: '${pair.type} $pubB64$suffix',
    fingerprint: sshPublicKeyFingerprint(pubBlob),
  );
}
