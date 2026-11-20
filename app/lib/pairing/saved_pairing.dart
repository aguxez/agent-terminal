/// What the phone keeps after a successful pairing. Written to secure storage;
/// nothing else on the phone is a secret.
library;

import 'dart:convert';
import 'dart:typed_data';

final class SavedPairing {
  const SavedPairing({
    required this.host,
    required this.addr,
    required this.serverKey,
    required this.session,
    required this.gatewayPort,
    required this.deviceKeyPkcs8,
    required this.devicePublicKey,
    required this.clientId,
    required this.deviceName,
    required this.pairedAt,
  });

  factory SavedPairing.fromJson(Map<String, Object?> m) => SavedPairing(
        host: m['host']! as String,
        addr: m['addr']! as String,
        serverKey: m['server_key']! as String,
        session: m['session']! as String,
        gatewayPort: m['gateway_port']! as int,
        deviceKeyPkcs8: base64Decode(m['device_key']! as String),
        devicePublicKey: m['device_public_key']! as String,
        clientId: m['client_id']! as String,
        deviceName: m['device_name']! as String,
        pairedAt: DateTime.fromMillisecondsSinceEpoch(m['paired_at']! as int, isUtc: true),
      );

  final String host;

  /// osewa server, `ip:port`.
  final String addr;

  /// Base64 osewa server key, pinned at pairing.
  final String serverKey;
  final String session;

  String get id => '$serverKey:$gatewayPort';

  /// The host's gateway port, reached through a forward to the host's loopback.
  final int gatewayPort;

  /// PKCS#8 DER of the device's Ed25519 key.
  final Uint8List deviceKeyPkcs8;

  /// The same key's raw public half, base64, as osewa wants it.
  final String devicePublicKey;

  /// Stable per install, so the host recognises this phone across pairings.
  final String clientId;
  final String deviceName;
  final DateTime pairedAt;

  Map<String, Object?> toJson() => {
        'host': host,
        'addr': addr,
        'server_key': serverKey,
        'session': session,
        'gateway_port': gatewayPort,
        'device_key': base64Encode(deviceKeyPkcs8),
        'device_public_key': devicePublicKey,
        'client_id': clientId,
        'device_name': deviceName,
        'paired_at': pairedAt.millisecondsSinceEpoch,
      };

  String encode() => jsonEncode(toJson());

  static SavedPairing? decode(String encoded) {
    try {
      return SavedPairing.fromJson(jsonDecode(encoded) as Map<String, Object?>);
    } on Object {
      return null;
    }
  }
}
