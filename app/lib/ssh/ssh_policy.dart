/// Post-quantum SSH algorithm policy, strict host-key pinning and shell quoting.
library;

import 'package:dartssh2/dartssh2.dart';

/// Key-exchange policy for SSH connections.
///
/// [postQuantumOnly] is the default: it offers only `mlkem768x25519-sha256`
/// (NIST FIPS 203 ML-KEM-768 + X25519 hybrid, OpenSSH 10.0+ default) so a
/// network attacker cannot silently downgrade a session to classical KEX
/// ("harvest now, decrypt later").
///
/// [preferPostQuantum] is an explicit compatibility opt-in for older servers
/// (pre-OpenSSH 9.9) that lack `mlkem768x25519-sha256`.
enum SshKexPolicy {
  postQuantumOnly,
  preferPostQuantum;

  static SshKexPolicy fromName(String? value) => switch (value) {
        'preferPostQuantum' => SshKexPolicy.preferPostQuantum,
        _ => SshKexPolicy.postQuantumOnly,
      };
}

/// Builds the [SSHAlgorithms] list for [policy].
///
/// Legacy SHA-1, CBC, and non-ETM MAC algorithms are never offered.
SSHAlgorithms sshAlgorithmsFor(SshKexPolicy policy) => SSHAlgorithms(
      kex: switch (policy) {
        SshKexPolicy.postQuantumOnly => const [SSHKexType.mlkem768x25519],
        SshKexPolicy.preferPostQuantum => const [
            SSHKexType.mlkem768x25519,
            SSHKexType.x25519Rfc,
            SSHKexType.x25519,
          ],
      },
      hostkey: const [
        SSHHostkeyType.ed25519,
        SSHHostkeyType.rsaSha512,
        SSHHostkeyType.rsaSha256,
        SSHHostkeyType.ecdsa521,
        SSHHostkeyType.ecdsa384,
        SSHHostkeyType.ecdsa256,
      ],
      cipher: const [
        SSHCipherType.chacha20poly1305,
        SSHCipherType.aes256gcm,
        SSHCipherType.aes128gcm,
      ],
      mac: const [
        SSHMacType.hmacSha256Etm,
        SSHMacType.hmacSha512Etm,
      ],
    );

/// Result of comparing a server's presented host key against the pinned key.
sealed class HostKeyVerdict {
  const HostKeyVerdict();
}

final class HostKeyMatched extends HostKeyVerdict {
  const HostKeyMatched();
}

final class HostKeyUnknown extends HostKeyVerdict {
  const HostKeyUnknown({required this.keyType, required this.fingerprint});

  final String keyType;
  final String fingerprint;
}

final class HostKeyChanged extends HostKeyVerdict {
  const HostKeyChanged({
    required this.expectedFingerprint,
    required this.actualFingerprint,
    required this.keyType,
  });

  final String expectedFingerprint;
  final String actualFingerprint;
  final String keyType;
}

/// Checks the server's [actualKeyType] and [actualFingerprint] against the
/// pinned key. Unknown and changed host keys are never accepted automatically.
HostKeyVerdict verifyPinnedHostKey({
  required String? pinnedFingerprint,
  String? pinnedKeyType,
  required String actualKeyType,
  required String actualFingerprint,
}) {
  final expected = pinnedFingerprint?.trim();
  final actual = actualFingerprint.trim();
  if (expected == null || expected.isEmpty) {
    return HostKeyUnknown(keyType: actualKeyType, fingerprint: actual);
  }
  final typeMatches =
      pinnedKeyType == null || pinnedKeyType.isEmpty || pinnedKeyType == actualKeyType;
  if (typeMatches && _constantTimeStringEquals(expected, actual)) {
    return const HostKeyMatched();
  }
  return HostKeyChanged(
    expectedFingerprint: expected,
    actualFingerprint: actual,
    keyType: actualKeyType,
  );
}

bool _constantTimeStringEquals(String a, String b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return diff == 0;
}

/// Quotes an argv vector for safe POSIX `/bin/sh` execution over SSH exec.
String shellQuoteArgv(List<String> argv) => argv.map(_shellQuoteWord).join(' ');

String _shellQuoteWord(String word) {
  if (word.isEmpty) return "''";
  return "'${word.replaceAll("'", r"'\''")}'";
}
