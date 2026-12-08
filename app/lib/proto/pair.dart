/// The pairing link and its HTTP pair exchange (crates/proto pair shapes).
library;

import 'dart:convert';

import 'json.dart';

const pairScheme = 'redil';
const pairHost = 'pair';

/// Transport carried by a pairing code (`osewa` when omitted).
enum PairTransport {
  osewa,
  ssh;

  static PairTransport fromName(String? value) => switch (value) {
        'ssh' => PairTransport.ssh,
        _ => PairTransport.osewa,
      };
}

/// What the QR code carries: base64url JSON inside `redil://pair?d=`.
final class PairCode {
  const PairCode({
    required this.v,
    required this.host,
    required this.addr,
    required this.serverKey,
    required this.session,
    required this.token,
    required this.expires,
    required this.pairUrl,
    required this.gatewayPort,
    this.transport = PairTransport.osewa,
    this.sshUser,
    this.sshHostKeyType,
  });

  factory PairCode.fromJson(Map<String, Object?> m) => PairCode(
        v: jsonInt(m, 'v'),
        host: jsonStr(m, 'host'),
        addr: jsonStr(m, 'addr'),
        serverKey: jsonStr(m, 'server_key'),
        session: jsonStr(m, 'session'),
        token: jsonStr(m, 'token'),
        expires: jsonInt(m, 'expires'),
        pairUrl: jsonStr(m, 'pair_url'),
        gatewayPort: jsonInt(m, 'gateway_port'),
        transport: PairTransport.fromName(m['transport'] as String?),
        sshUser: m['ssh_user'] as String?,
        sshHostKeyType: m['ssh_host_key_type'] as String?,
      );

  final int v;

  /// Display name of the host ("devbox").
  final String host;

  /// osewa server address (`ip:port`) or SSH server address (`host:port`).
  final String addr;

  /// osewa server key (base64) or pinned SSH host-key SHA-256 fingerprint.
  final String serverKey;

  /// herdr session name.
  final String session;
  final String token;

  /// Unix seconds after which the token is refused.
  final int expires;

  /// HTTPS URL the phone posts [PairRequest] to.
  final String pairUrl;
  final int gatewayPort;
  final PairTransport transport;
  final String? sshUser;
  final String? sshHostKeyType;

  bool isExpired(DateTime now) =>
      !now.toUtc().isBefore(DateTime.fromMillisecondsSinceEpoch(expires * 1000, isUtc: true));

  Map<String, Object?> toJson() => {
        'v': v,
        'host': host,
        'addr': addr,
        'server_key': serverKey,
        'session': session,
        'token': token,
        'expires': expires,
        'pair_url': pairUrl,
        'gateway_port': gatewayPort,
        if (transport == PairTransport.ssh) 'transport': transport.name,
        if (sshUser != null) 'ssh_user': sshUser,
        if (sshHostKeyType != null) 'ssh_host_key_type': sshHostKeyType,
      };
}

final class PairRequest {
  const PairRequest({
    required this.token,
    required this.deviceName,
    required this.key,
    this.sshPublicKey,
  });

  final String token;
  final String deviceName;

  /// Base64 of the raw 32 bytes of the phone's Ed25519 public key.
  final String key;

  /// OpenSSH public key line (`ssh-ed25519 ...`) when pairing an SSH code.
  final String? sshPublicKey;

  factory PairRequest.fromJson(Map<String, Object?> m) => PairRequest(
        token: jsonStr(m, 'token'),
        deviceName: jsonStr(m, 'device_name'),
        key: jsonStr(m, 'key'),
        sshPublicKey: m['ssh_public_key'] as String?,
      );

  Map<String, Object?> toJson() => {
        'token': token,
        'device_name': deviceName,
        'key': key,
        if (sshPublicKey != null) 'ssh_public_key': sshPublicKey,
      };
}

sealed class PairResponse {
  const PairResponse();

  factory PairResponse.fromJson(Map<String, Object?> m) => switch (jsonStr(m, 'result')) {
        'paired' => Paired(serverKey: jsonStr(m, 'server_key'), port: jsonInt(m, 'port')),
        'expired' => const PairExpired(),
        'refused' => PairRefused(jsonStr(m, 'reason')),
        final other => throw FormatException('unknown pair result: $other'),
      };

  Map<String, Object?> toJson();
}

final class Paired extends PairResponse {
  const Paired({required this.serverKey, required this.port});

  final String serverKey;
  final int port;

  @override
  Map<String, Object?> toJson() => {'result': 'paired', 'server_key': serverKey, 'port': port};
}

final class PairExpired extends PairResponse {
  const PairExpired();

  @override
  Map<String, Object?> toJson() => {'result': 'expired'};
}

final class PairRefused extends PairResponse {
  const PairRefused(this.reason);

  final String reason;

  @override
  Map<String, Object?> toJson() => {'result': 'refused', 'reason': reason};
}

/// Why a scanned link could not become a [PairCode].
enum PairLinkError {
  /// Not a `redil://pair` link at all.
  notACode,

  /// The link, but its payload is not a pair code.
  badPayload,
}

sealed class PairLinkResult {
  const PairLinkResult();
}

final class LinkCode extends PairLinkResult {
  const LinkCode(this.code);

  final PairCode code;
}

final class LinkRejected extends PairLinkResult {
  const LinkRejected(this.error);

  final PairLinkError error;
}

abstract final class PairLink {
  /// `redil://pair?d=<base64url JSON PairCode>`, the exact string the QR code holds.
  static String encode(PairCode code) {
    final payload = base64Url.encode(utf8.encode(jsonEncode(code.toJson()))).replaceAll('=', '');
    return '$pairScheme://$pairHost?d=$payload';
  }

  static PairLinkResult decode(String link) {
    final Uri uri;
    try {
      uri = Uri.parse(link.trim());
    } on FormatException {
      return const LinkRejected(PairLinkError.notACode);
    }
    if (uri.scheme != pairScheme || uri.host != pairHost) {
      return const LinkRejected(PairLinkError.notACode);
    }
    final payload = uri.queryParameters['d'];
    if (payload == null || payload.isEmpty) {
      return const LinkRejected(PairLinkError.notACode);
    }
    try {
      final padded = payload.padRight((payload.length + 3) & ~3, '=');
      final raw = utf8.decode(base64Url.decode(padded));
      return LinkCode(PairCode.fromJson(jsonObject(raw)));
    } on FormatException {
      return const LinkRejected(PairLinkError.badPayload);
    }
  }
}
