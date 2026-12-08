/// Turning a scanned link into a saved pairing: decode, check expiry, post the
/// device key, keep what Home needs.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:at_native/at_native.dart';
import 'package:http/http.dart' as http;

import '../proto/pair.dart';
import '../ssh/ssh_key.dart';
import '../ssh/ssh_key_store.dart';
import '../ssh/ssh_policy.dart';
import 'pair_store.dart';
import 'saved_pairing.dart';

sealed class PairOutcome {
  const PairOutcome();
}

final class PairSucceeded extends PairOutcome {
  const PairSucceeded(this.pairing);

  final SavedPairing pairing;
}

enum PairProblemKind { notACode, badPayload, expired, unreachable, refused }

final class PairFailed extends PairOutcome {
  const PairFailed(this.kind, {this.reason});

  final PairProblemKind kind;

  /// The host's own words when it refused.
  final String? reason;
}

final class PairingService {
  PairingService({
    required this.native,
    required this.store,
    required this.deviceName,
    SshKeyStore? sshKeys,
    http.Client? client,
    DateTime Function()? now,
    this.timeout = const Duration(seconds: 10),
  })  : _sshKeys = sshKeys ?? SecureSshKeyStore(),
        _client = client ?? http.Client(),
        _now = now ?? DateTime.now;

  final AtNative native;
  final PairStore store;
  final String deviceName;
  final SshKeyStore _sshKeys;
  final http.Client _client;
  final DateTime Function() _now;

  /// A host that never answers must not hold the pairing screen forever.
  final Duration timeout;

  /// A paste-link fallback for testing without a camera.
  Future<PairOutcome> pairFromLink(String link) async {
    final result = PairLink.decode(link);
    return switch (result) {
      LinkRejected() => PairFailed(switch (result.error) {
          PairLinkError.notACode => PairProblemKind.notACode,
          PairLinkError.badPayload => PairProblemKind.badPayload,
        }),
      LinkCode() => pair(result.code),
    };
  }

  Future<PairOutcome> pair(PairCode code) async {
    if (code.isExpired(_now())) return const PairFailed(PairProblemKind.expired);

    final isSsh = code.transport == PairTransport.ssh;
    final SshKeyPair? sshKey = isSsh ? await _sshKeys.getOrCreate() : null;
    final DeviceKey? osewaKey = isSsh ? null : native.generateKey();
    final request = PairRequest(
      token: code.token,
      deviceName: deviceName,
      key: isSsh ? sshKey!.fingerprint : osewaKey!.publicKey,
      sshPublicKey: sshKey?.publicKeyOpenSsh,
    );
    final http.Response response;
    try {
      response = await _client
          .post(
            Uri.parse(code.pairUrl),
            headers: const {'content-type': 'application/json'},
            body: jsonEncode(request.toJson()),
          )
          .timeout(timeout);
    } on Object {
      // No route, DNS, TLS or a timeout all read the same to the user.
      return const PairFailed(PairProblemKind.unreachable);
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      return const PairFailed(PairProblemKind.unreachable);
    }

    final PairResponse parsed;
    try {
      parsed = PairResponse.fromJson(
        jsonDecode(response.body) as Map<String, Object?>,
      );
    } on Object {
      return const PairFailed(PairProblemKind.unreachable);
    }

    return switch (parsed) {
      PairExpired() => const PairFailed(PairProblemKind.expired),
      PairRefused() => PairFailed(PairProblemKind.refused, reason: parsed.reason),
      Paired() => isSsh
          ? await _saveSsh(code, parsed, sshKey!)
          : await _save(code, parsed, osewaKey!),
    };
  }

  /// Saves a manually verified SSH host (after TOFU host-key confirmation).
  Future<SavedPairing> saveManualSsh({
    required String sshHost,
    required int sshPort,
    required String sshUser,
    required String session,
    required int gatewayPort,
    required String hostKeyFingerprint,
    String? hostKeyType,
    SshKexPolicy kexPolicy = SshKexPolicy.postQuantumOnly,
    String? displayHost,
  }) async {
    final key = await _sshKeys.getOrCreate();
    final clientId = await _existingClientId() ?? _newClientId();
    final pairing = SavedPairing.ssh(
      host: (displayHost != null && displayHost.trim().isNotEmpty) ? displayHost.trim() : sshHost,
      ssh: SshConfig(
        sshHost: sshHost,
        sshPort: sshPort,
        sshUser: sshUser,
        hostKeyFingerprint: hostKeyFingerprint,
        hostKeyType: hostKeyType,
        privateKeyPem: key.privateKeyPem,
        publicKeyOpenSsh: key.publicKeyOpenSsh,
        kexPolicy: kexPolicy,
      ),
      session: session,
      gatewayPort: gatewayPort,
      clientId: clientId,
      deviceName: deviceName,
      pairedAt: _now(),
    );
    await store.write(pairing);
    return pairing;
  }

  Future<PairOutcome> _saveSsh(PairCode code, Paired paired, SshKeyPair key) async {
    final (sshHost, defaultPort) = _splitHostPort(code.addr, fallbackPort: 22);
    final sshPort = paired.port > 0 ? paired.port : defaultPort;
    final fingerprint = paired.serverKey.trim().isNotEmpty ? paired.serverKey : code.serverKey;
    final clientId = await _existingClientId() ?? _newClientId();
    final pairing = SavedPairing.ssh(
      host: code.host,
      ssh: SshConfig(
        sshHost: sshHost,
        sshPort: sshPort,
        sshUser: code.sshUser ?? '',
        hostKeyFingerprint: fingerprint,
        hostKeyType: code.sshHostKeyType,
        privateKeyPem: key.privateKeyPem,
        publicKeyOpenSsh: key.publicKeyOpenSsh,
      ),
      session: code.session,
      gatewayPort: code.gatewayPort,
      clientId: clientId,
      deviceName: deviceName,
      pairedAt: _now(),
    );
    await store.write(pairing);
    return PairSucceeded(pairing);
  }

  static (String, int) _splitHostPort(String addr, {required int fallbackPort}) {
    final colon = addr.lastIndexOf(':');
    if (colon < 0 || addr.substring(colon + 1).contains(']')) {
      return (addr, fallbackPort);
    }
    final host = addr.substring(0, colon);
    final port = int.tryParse(addr.substring(colon + 1)) ?? fallbackPort;
    return (host, port);
  }

  Future<PairOutcome> _save(PairCode code, Paired paired, DeviceKey key) async {
    final clientId = await _existingClientId() ?? _newClientId();
    final pairing = SavedPairing(
      host: code.host,
      addr: _addrWithPort(code.addr, paired.port),
      serverKey: paired.serverKey,
      session: code.session,
      gatewayPort: code.gatewayPort,
      deviceKeyPkcs8: key.pkcs8,
      devicePublicKey: key.publicKey,
      clientId: clientId,
      deviceName: deviceName,
      pairedAt: _now(),
    );
    await store.write(pairing);
    return PairSucceeded(pairing);
  }

  /// The host may report the port it listens on; the QR code's address is authoritative otherwise.
  static String _addrWithPort(String addr, int port) {
    final colon = addr.lastIndexOf(':');
    if (colon < 0) return '$addr:$port';
    return '${addr.substring(0, colon)}:$port';
  }

  Future<String?> _existingClientId() async => (await store.read())?.clientId;

  static String _newClientId() {
    final random = Random.secure();
    return base64Url
        .encode(List<int>.generate(16, (_) => random.nextInt(256)))
        .replaceAll('=', '');
  }

  void close() => _client.close();
}

/// Names the phone shows for itself in the pair request.
String defaultDeviceName() {
  if (Platform.isAndroid) return 'Android phone';
  if (Platform.isIOS) return 'iPhone';
  if (Platform.isMacOS) return 'Mac';
  return 'Phone';
}
