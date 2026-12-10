/// What the phone keeps after a successful pairing. Written to secure storage;
/// nothing else on the phone is a secret.
library;

import 'dart:convert';
import 'dart:typed_data';

import '../ssh/ssh_link.dart';
import '../ssh/ssh_policy.dart';

/// How the phone reaches a saved host: one active transport at a time.
enum HostTransport {
  osewa,
  ssh;

  static HostTransport fromName(String? value) => switch (value) {
        'ssh' => HostTransport.ssh,
        _ => HostTransport.osewa,
      };
}

/// SSH connection parameters kept in secure storage for an SSH-backed host.
final class SshConfig {
  const SshConfig({
    required this.sshHost,
    this.sshPort = 22,
    required this.sshUser,
    required this.hostKeyFingerprint,
    this.hostKeyType,
    required this.privateKeyPem,
    required this.publicKeyOpenSsh,
    this.kexPolicy = SshKexPolicy.postQuantumOnly,
  });

  factory SshConfig.fromJson(Map<String, Object?> m) => SshConfig(
        sshHost: m['ssh_host']! as String,
        sshPort: m['ssh_port'] as int? ?? 22,
        sshUser: m['ssh_user']! as String,
        hostKeyFingerprint: m['host_key_fingerprint']! as String,
        hostKeyType: m['host_key_type'] as String?,
        privateKeyPem: m['private_key_pem']! as String,
        publicKeyOpenSsh: m['public_key_openssh']! as String,
        kexPolicy: SshKexPolicy.fromName(m['kex_policy'] as String?),
      );

  final String sshHost;
  final int sshPort;
  final String sshUser;
  final String hostKeyFingerprint;
  final String? hostKeyType;
  final String privateKeyPem;
  final String publicKeyOpenSsh;
  final SshKexPolicy kexPolicy;

  SshLinkOptions toLinkOptions({Duration keepAliveInterval = sshKeepAliveInterval}) => SshLinkOptions(
        keepAliveInterval: keepAliveInterval,
        sshHost: sshHost,
        sshPort: sshPort,
        sshUser: sshUser,
        privateKeyPem: privateKeyPem,
        hostKeyFingerprint: hostKeyFingerprint,
        hostKeyType: hostKeyType,
        kexPolicy: kexPolicy,
      );

  Map<String, Object?> toJson() => {
        'ssh_host': sshHost,
        'ssh_port': sshPort,
        'ssh_user': sshUser,
        'host_key_fingerprint': hostKeyFingerprint,
        if (hostKeyType != null) 'host_key_type': hostKeyType,
        'private_key_pem': privateKeyPem,
        'public_key_openssh': publicKeyOpenSsh,
        'kex_policy': kexPolicy.name,
      };
}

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
    this.transport = HostTransport.osewa,
    this.ssh,
  });

  SavedPairing.ssh({
    required this.host,
    required SshConfig this.ssh,
    required this.session,
    this.gatewayPort = 7461,
    required this.clientId,
    required this.deviceName,
    required this.pairedAt,
  })  : transport = HostTransport.ssh,
        addr = '${ssh.sshHost}:${ssh.sshPort}',
        serverKey = ssh.hostKeyFingerprint,
        deviceKeyPkcs8 = Uint8List(0),
        devicePublicKey = ssh.publicKeyOpenSsh;

  factory SavedPairing.fromJson(Map<String, Object?> m) {
    final transport = HostTransport.fromName(m['transport'] as String?);
    final sshRaw = m['ssh'];
    final ssh = sshRaw is Map<String, Object?> ? SshConfig.fromJson(sshRaw) : null;
    if (transport == HostTransport.ssh && ssh != null) {
      return SavedPairing.ssh(
        host: m['host']! as String,
        ssh: ssh,
        session: m['session']! as String,
        gatewayPort: m['gateway_port'] as int? ?? 7461,
        clientId: m['client_id']! as String,
        deviceName: m['device_name']! as String,
        pairedAt: DateTime.fromMillisecondsSinceEpoch(m['paired_at']! as int, isUtc: true),
      );
    }
    return SavedPairing(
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
  }

  final String host;
  final HostTransport transport;
  final SshConfig? ssh;

  /// osewa server (`ip:port`) or SSH server (`host:port`).
  final String addr;

  /// Base64 osewa server key or pinned SSH host-key SHA-256 fingerprint.
  final String serverKey;
  final String session;

  String get id {
    final config = ssh;
    if (transport == HostTransport.ssh && config != null) {
      return 'ssh:${config.sshUser}@${config.sshHost}:${config.sshPort}:$gatewayPort';
    }
    return '$serverKey:$gatewayPort';
  }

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
        if (transport == HostTransport.ssh && ssh != null) ...{
          'transport': transport.name,
          'ssh': ssh!.toJson(),
        },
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
