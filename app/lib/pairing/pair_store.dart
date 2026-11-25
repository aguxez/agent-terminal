/// Paired hosts in the platform keystore, with the active host first.
library;

import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../secure_storage.dart';
import 'saved_pairing.dart';

abstract class PairStore {
  Future<List<SavedPairing>> readHosts();
  Future<void> writeHosts(List<SavedPairing> hosts);

  Future<SavedPairing?> read() async => (await readHosts()).firstOrNull;

  Future<void> write(SavedPairing pairing) async {
    final hosts = await readHosts();
    await writeHosts([
      pairing,
      ...hosts.where((host) => host.id != pairing.id),
    ]);
  }

  Future<void> clear() => writeHosts(const []);
}

final class SecurePairStore extends PairStore {
  SecurePairStore({FlutterSecureStorage? storage})
      : _storage = storage ?? secureStorage;

  static const _key = 'at.pairing';

  final FlutterSecureStorage _storage;

  @override
  Future<List<SavedPairing>> readHosts() async {
    try {
      final raw = await _storage.read(key: _key);
      if (raw == null) return const [];
      final decoded = jsonDecode(raw) as Object?;
      if (decoded is Map<String, Object?>) return [SavedPairing.fromJson(decoded)];
      return [
        for (final row in decoded as List<Object?>)
          SavedPairing.fromJson(row as Map<String, Object?>),
      ];
    } on Object {
      return const [];
    }
  }

  @override
  Future<void> writeHosts(List<SavedPairing> hosts) => hosts.isEmpty
      ? _storage.delete(key: _key)
      : _storage.write(key: _key, value: jsonEncode(hosts));
}

final class MemoryPairStore extends PairStore {
  MemoryPairStore([SavedPairing? pairing]) : _hosts = [?pairing];

  List<SavedPairing> _hosts;

  @override
  Future<List<SavedPairing>> readHosts() async => _hosts;

  @override
  Future<void> writeHosts(List<SavedPairing> hosts) async =>
      _hosts = List.unmodifiable(hosts);
}
