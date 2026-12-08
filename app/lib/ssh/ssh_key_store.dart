/// Persistent Ed25519 device SSH keypair in platform secure storage.
library;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../secure_storage.dart';
import 'ssh_key.dart';

abstract class SshKeyStore {
  Future<SshKeyPair> getOrCreate();
  Future<SshKeyPair> rotate();
}

final class SecureSshKeyStore extends SshKeyStore {
  SecureSshKeyStore({FlutterSecureStorage? storage})
      : _storage = storage ?? secureStorage;

  static const _key = 'at.ssh.device_key';

  final FlutterSecureStorage _storage;
  SshKeyPair? _cached;

  @override
  Future<SshKeyPair> getOrCreate() async {
    final cached = _cached;
    if (cached != null) return cached;
    final pem = await _storage.read(key: _key);
    if (pem != null && pem.trim().isNotEmpty) {
      try {
        final parsed = parseSshKeyPair(pem);
        _cached = parsed;
        return parsed;
      } on FormatException {
        // Corrupted value: replace with a fresh keypair.
      }
    }
    return rotate();
  }

  @override
  Future<SshKeyPair> rotate() async {
    final pair = await generateSshKeyPair();
    await _storage.write(key: _key, value: pair.privateKeyPem);
    _cached = pair;
    return pair;
  }
}

final class MemorySshKeyStore extends SshKeyStore {
  MemorySshKeyStore([this._pair]);

  SshKeyPair? _pair;

  @override
  Future<SshKeyPair> getOrCreate() async => _pair ??= await generateSshKeyPair();

  @override
  Future<SshKeyPair> rotate() async => _pair = await generateSshKeyPair();
}
