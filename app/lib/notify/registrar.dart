/// When this phone registers with the host for pushes, and what it says
/// (decision AL). The host keeps each phone's registration and filters before
/// sending, so the phone re-registers on every connection and whenever its
/// kinds change.
///
/// Nothing here touches I/O: the token comes from [PushTokenSource] and the key
/// from the phone's [NotificationKeyPair], and both are handed in.
library;

import 'dart:convert';

import 'package:at_native/at_native.dart';
import 'package:flutter/foundation.dart';

import '../pairing/saved_pairing.dart';
import '../proto/messages.dart';
import '../state/app_state.dart';
import 'key.dart';
import 'oneshot.dart';

/// Where this phone's push token comes from: FCM on Android, APNs on iOS, and
/// on a desktop [LinkPushTokens]. The
/// plugin that provides one is not part of this build, so the default answers
/// no token and nothing is registered.
abstract interface class PushTokenSource {
  /// The token now, or null when this phone cannot take pushes.
  Future<String?> token();

  /// A new token from the OS, when it rotates one.
  Stream<String> get refreshes;
}

final class NoPushTokens implements PushTokenSource {
  const NoPushTokens();

  @override
  Future<String?> token() async => null;

  @override
  Stream<String> get refreshes => const Stream.empty();
}

/// A desktop has no push service: the host sends its notes down the gateway
/// link, so the token only has to be something.
final class LinkPushTokens implements PushTokenSource {
  const LinkPushTokens();

  @override
  Future<String?> token() async => 'link';

  @override
  Stream<String> get refreshes => const Stream.empty();
}

/// How the host reaches an app on [platform].
PushPlatform pushPlatformFor(TargetPlatform platform) => switch (platform) {
      TargetPlatform.android => PushPlatform.android,
      TargetPlatform.iOS => PushPlatform.ios,
      TargetPlatform.macOS || TargetPlatform.linux || TargetPlatform.windows || TargetPlatform.fuchsia => PushPlatform.desktop,
    };

/// Remembers what this phone last told each host, so a state change that
/// changes nothing sends nothing, and a new connection re-registers from
/// scratch. Who sends, and one at a time, is the caller's.
///
/// A phone paired with several hosts registers with every one of them: the
/// host that is open, over its live connection ([due]), and each other host
/// over a short link of its own ([dueOffline]).
final class PushRegistrar {
  /// The registration each host was last told, by host id, as one string.
  final Map<String, String> _sent = {};
  int _request = 0;

  /// The `register_push` due now on the live connection to [hostId], or null
  /// when the host already knows.
  RegisterPushMsg? due({
    required String hostId,
    required AppState state,
    required String? token,
    required NotificationKeyPair key,
    required String device,
    required Set<NotifyKind> kinds,
    required PushPlatform platform,
  }) {
    if (state.connection != Connection.live) {
      // The host keeps nothing across connections, so a redial starts over.
      _sent.remove(hostId);
      return null;
    }
    // A host that cannot send pushes will not start by trying again.
    if (state.push is PushUnsupported) return null;
    return dueOffline(
      hostId: hostId,
      token: token,
      key: key,
      device: device,
      kinds: state.goalDoneNotes ? kinds : kinds.difference(const {NotifyKind.done}),
      platform: platform,
    );
  }

  /// The `register_push` due for [hostId] over a link opened for it, or null
  /// when it was told this already.
  RegisterPushMsg? dueOffline({
    required String hostId,
    required String? token,
    required NotificationKeyPair key,
    required String device,
    required Set<NotifyKind> kinds,
    required PushPlatform platform,
  }) {
    if (token == null || token.isEmpty) {
      _sent.remove(hostId);
      return null;
    }
    final registration = PushRegistration(
      platform: platform,
      token: token,
      key: key.publicKeyB64,
      device: device,
      kinds: [for (final kind in NotifyKind.values) if (kinds.contains(kind)) kind],
    );
    final signature = jsonEncode(registration.toJson());
    if (_sent[hostId] == signature) return null;
    _sent[hostId] = signature;
    return RegisterPushMsg(request: ++_request, push: registration);
  }

  /// Starts over for [hostId]: the next [due] sends.
  void resetHost(String hostId) => _sent.remove(hostId);

  /// Starts over for every host.
  void reset() => _sent.clear();

  /// This phone no longer pairs with [hostId].
  void forgetHost(String hostId) => _sent.remove(hostId);
}

/// What one registration over a link of its own came to.
final class OfflineRegistration {
  const OfflineRegistration.registered() : failure = null;

  const OfflineRegistration.failed(String this.failure);

  /// Why the host did not keep it, or null when it did.
  final String? failure;
}

/// [message] as a host that knows no [NotifyKind.done] can read it.
RegisterPushMsg _withoutDone(RegisterPushMsg message) {
  final push = message.push;
  return RegisterPushMsg(
    request: message.request,
    push: PushRegistration(
      platform: push.platform,
      token: push.token,
      key: push.key,
      device: push.device,
      kinds: [for (final kind in push.kinds) if (kind != NotifyKind.done) kind],
    ),
  );
}

/// Opens [pairing]'s gateway, says Hello, registers, and hangs up.
Future<OfflineRegistration> registerOffline({
  required SavedPairing pairing,
  required RegisterPushMsg message,
  required AtNative native,
}) async {
  OneShot? talk;
  try {
    talk = await OneShot.open(pairing: pairing, native: native);
    final greeting = await talk.next();
    if (greeting is RefusedMsg) return OfflineRegistration.failed(greeting.reason);
    talk.send(greeting is Welcome && greeting.goalDoneNotes ? message : _withoutDone(message));
    await talk.flush();
    while (true) {
      final msg = await talk.next();
      switch (msg) {
        case null:
          return const OfflineRegistration.failed('the host did not answer');
        case PushRegisteredMsg() when msg.request == message.request:
          return const OfflineRegistration.registered();
        case PushFailedMsg() when msg.request == message.request:
          return OfflineRegistration.failed(msg.reason);
        case RefusedMsg():
          return OfflineRegistration.failed(msg.reason);
        default:
      }
    }
  } on Object catch (error) {
    return OfflineRegistration.failed('$error');
  } finally {
    await talk?.close();
  }
}

/// Opens [pairing]'s gateway and asks it to stop notifying the phone whose
/// notification key is [key].
Future<void> unregisterOffline({
  required SavedPairing pairing,
  required String key,
  required AtNative native,
}) async {
  OneShot? talk;
  try {
    talk = await OneShot.open(pairing: pairing, native: native);
    if (await talk.next() is RefusedMsg) return;
    talk.send(UnregisterPushMsg(request: 1, key: key));
    await talk.flush();
    while (true) {
      final msg = await talk.next();
      if (msg == null || msg is PushRegisteredMsg || msg is PushFailedMsg || msg is RefusedMsg) return;
    }
  } finally {
    await talk?.close();
  }
}
