/// The phone's X25519 key for notifications (decision AL). It is not the
/// Ed25519 key osewa pairs with: one signs and one is used to open sealed
/// notes, and only the second one has to be readable from the lock screen.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// Raw 32-byte halves; base64 in storage and on the wire, never hex.
final class NotificationKeyPair {
  const NotificationKeyPair({required this.privateKey, required this.publicKey});

  final Uint8List privateKey;
  final Uint8List publicKey;

  /// What `RegisterPush` carries: standard base64 of the raw public key.
  String get publicKeyB64 => base64Encode(publicKey);
}

/// Where the notification key lives: the platform keystore on a phone, memory
/// in tests.
abstract interface class NotificationKeyStore {
  /// The phone's key pair, made on first use and kept since.
  Future<NotificationKeyPair> read();
}

/// The key cannot be read or made: notifications cannot be opened, so nothing
/// is registered rather than a key the app would lose on the next start.
final class NotificationKeyError implements Exception {
  const NotificationKeyError(this.reason);

  final String reason;

  @override
  String toString() => 'NotificationKeyError: $reason';
}

final class SecureNotificationKeyStore implements NotificationKeyStore {
  SecureNotificationKeyStore({FlutterSecureStorage? storage})
      : _storage = storage ??
            const FlutterSecureStorage(
              // The lock screen decrypts, so the key opens after the first
              // unlock: no biometric gate on Android, `first_unlock` on iOS
              // (the default there needs the phone unlocked), and the login
              // keychain on macOS so unsigned local builds need no team entitlement.
              aOptions: AndroidOptions(),
              iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock),
              mOptions: MacOsOptions(usesDataProtectionKeychain: false),
            );

  static const _key = 'at.notify.key';

  final FlutterSecureStorage _storage;

  /// One read at a time: two callers on a fresh phone must not make two keys.
  Future<NotificationKeyPair>? _pair;

  @override
  Future<NotificationKeyPair> read() => _pair ??= _readOrCreate();

  Future<NotificationKeyPair> _readOrCreate() async {
    try {
      final raw = await _storage.read(key: _key);
      if (raw != null) return _decode(raw);
      final made = await newNotificationKeyPair();
      await _storage.write(key: _key, value: _encode(made));
      return made;
    } on Object catch (error) {
      _pair = null;
      throw NotificationKeyError('the keystore did not give the notification key: $error');
    }
  }

  static String _encode(NotificationKeyPair pair) => jsonEncode({
        'private': base64Encode(pair.privateKey),
        'public': base64Encode(pair.publicKey),
      });

  static NotificationKeyPair _decode(String raw) {
    final m = jsonDecode(raw) as Map<String, Object?>;
    final privateKey = base64Decode(m['private'] as String);
    final publicKey = base64Decode(m['public'] as String);
    if (privateKey.length != 32 || publicKey.length != 32) {
      throw const NotificationKeyError('the stored notification key is not 32 bytes');
    }
    return NotificationKeyPair(
      privateKey: Uint8List.fromList(privateKey),
      publicKey: Uint8List.fromList(publicKey),
    );
  }
}

final class MemoryNotificationKeyStore implements NotificationKeyStore {
  MemoryNotificationKeyStore([NotificationKeyPair? pair]) : _pair = pair;

  NotificationKeyPair? _pair;

  @override
  Future<NotificationKeyPair> read() async => _pair ??= await newNotificationKeyPair();
}

/// A fresh X25519 pair, both halves raw, as the seal construction reads them.
Future<NotificationKeyPair> newNotificationKeyPair() async {
  final pair = await X25519().newKeyPair();
  final publicKey = await pair.extractPublicKey();
  return NotificationKeyPair(
    privateKey: Uint8List.fromList(await pair.extractPrivateKeyBytes()),
    publicKey: Uint8List.fromList(publicKey.bytes),
  );
}
