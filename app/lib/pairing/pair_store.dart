/// Where the pairing lives: the platform keystore on a phone, memory in tests.
library;

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'saved_pairing.dart';

abstract interface class PairStore {
  Future<SavedPairing?> read();
  Future<void> write(SavedPairing pairing);
  Future<void> clear();
}

final class SecurePairStore implements PairStore {
  SecurePairStore({FlutterSecureStorage? storage})
      : _storage = storage ??
            const FlutterSecureStorage();

  static const _key = 'at.pairing';

  final FlutterSecureStorage _storage;

  @override
  Future<SavedPairing?> read() async {
    try {
      final raw = await _storage.read(key: _key);
      return raw == null ? null : SavedPairing.decode(raw);
    } on Object {
      // A blocked keystore must not make the app unusable; the user re-pairs.
      return null;
    }
  }

  @override
  Future<void> write(SavedPairing pairing) =>
      _storage.write(key: _key, value: pairing.encode());

  @override
  Future<void> clear() => _storage.delete(key: _key);
}

final class MemoryPairStore implements PairStore {
  MemoryPairStore([this._pairing]);

  SavedPairing? _pairing;

  @override
  Future<SavedPairing?> read() async => _pairing;

  @override
  Future<void> write(SavedPairing pairing) async => _pairing = pairing;

  @override
  Future<void> clear() async => _pairing = null;
}
