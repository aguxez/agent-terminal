import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// The store pairings and settings live in. On macOS it is the login
/// keychain: the data-protection keychain needs a Keychain Sharing
/// entitlement, which a build signed without a team cannot carry.
const secureStorage = FlutterSecureStorage(
  mOptions: MacOsOptions(usesDataProtectionKeychain: false),
);
