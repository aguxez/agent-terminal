/// Firebase Cloud Messaging as the phone's push channel (decision AL): the token
/// the host sends to, and the sealed notes it sends back.
///
/// Google only ever carries the ciphertext, as a data message with one string,
/// `envelope`, that [NotifyInbox.receive] opens. Nothing here is committed
/// configuration: the Firebase project comes in at build time as
/// `--dart-define=FIREBASE_API_KEY=… FIREBASE_APP_ID=… FIREBASE_SENDER_ID=…
/// FIREBASE_PROJECT_ID=…`, and without all four the phone has no token and
/// registers for nothing.
library;

import 'dart:async';
import 'dart:ui';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';

import '../state/settings.dart';
import 'background.dart';
import 'inbox.dart';
import 'key.dart';
import 'post.dart';
import 'registrar.dart';

const _apiKey = String.fromEnvironment('FIREBASE_API_KEY');
const _appId = String.fromEnvironment('FIREBASE_APP_ID');
const _senderId = String.fromEnvironment('FIREBASE_SENDER_ID');
const _projectId = String.fromEnvironment('FIREBASE_PROJECT_ID');

/// The Firebase project this build was given, or null when it was given none.
FirebaseOptions? firebaseOptions() {
  if (_apiKey.isEmpty || _appId.isEmpty || _senderId.isEmpty || _projectId.isEmpty) return null;
  return const FirebaseOptions(apiKey: _apiKey, appId: _appId, messagingSenderId: _senderId, projectId: _projectId);
}

/// The sealed envelope a data message carries, or null when it is not one of
/// ours: the only thing the app takes from a message.
String? envelopeOf(Map<String, Object?> data) => switch (data['envelope']) {
      final String envelope when envelope.isNotEmpty => envelope,
      _ => null,
    };

/// Hands a data message's envelope to the inbox; anything else is dropped.
Future<void> receiveFcm(NotifyInbox inbox, Map<String, Object?> data) async {
  final envelope = envelopeOf(data);
  if (envelope == null) {
    debugPrint('notify: a push without an envelope');
    return;
  }
  await inbox.receive(envelope);
}

/// A push that arrives while the app is closed or in the background: a new
/// isolate, so it builds its own inbox over the same keystore and shade.
@pragma('vm:entry-point')
Future<void> fcmBackground(RemoteMessage message) async {
  DartPluginRegistrant.ensureInitialized();
  final options = firebaseOptions();
  if (options == null) return;
  await Firebase.initializeApp(options: options);
  final settings = await SecureSettingsStore().read();
  final inbox = NotifyInbox(
    keys: SecureNotificationKeyStore(),
    poster: PluginPoster(answerHandler: notifyActionMain),
    answerWhileLocked: () => settings.answerWhileLocked,
  );
  await receiveFcm(inbox, {...message.data});
}

final class FcmPush implements PushTokenSource {
  FcmPush._(this._messaging);

  final FirebaseMessaging _messaging;

  /// Brings Firebase up and registers the background handler, or null when the
  /// build has no project or Firebase will not start: the phone then has no
  /// token and the app carries on without pushes.
  static Future<FcmPush?> start() async {
    final options = firebaseOptions();
    if (options == null) return null;
    try {
      await Firebase.initializeApp(options: options);
      FirebaseMessaging.onBackgroundMessage(fcmBackground);
      return FcmPush._(FirebaseMessaging.instance);
    } on Object catch (error) {
      debugPrint('notify: Firebase did not start: $error');
      return null;
    }
  }

  /// Envelopes that arrive while the app is open.
  Stream<String> get notes => FirebaseMessaging.onMessage
      .map((message) => envelopeOf({...message.data}))
      .where((envelope) => envelope != null)
      .cast<String>();

  @override
  Future<String?> token() async {
    try {
      return await _messaging.getToken();
    } on Object catch (error) {
      debugPrint('notify: no push token: $error');
      return null;
    }
  }

  @override
  Stream<String> get refreshes => _messaging.onTokenRefresh;
}
