/// Picks the native layer: the real one from at_native, or the fake for a desk
/// or a test, then hands it to the app.
library;

import 'package:at_native/at_native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'app.dart';
import 'native/fake_at_native.dart';
import 'notify/fcm.dart';
import 'notify/key.dart';
import 'notify/registrar.dart';
import 'pairing/pair_store.dart';
import 'pairing/pairing_service.dart';
import 'proto/messages.dart';
import 'state/settings.dart';

const _useFake = bool.fromEnvironment('AT_FAKE');

/// With AT_FAKE, forwards go to this gateway instead of the paired address, so
/// the app can be driven against a gateway on the dev machine.
const _fakeHost = String.fromEnvironment('AT_FAKE_HOST', defaultValue: '');
const _fakePort = int.fromEnvironment('AT_FAKE_GATEWAY_PORT', defaultValue: 7461);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final desktop = pushPlatformFor(defaultTargetPlatform) == PushPlatform.desktop;
  final fcm = desktop ? null : await FcmPush.start();
  final native = _useFake
      ? FakeAtNative(
          forwardTarget: _fakeHost.isEmpty ? null : (_fakeHost, _fakePort),
        )
      : AtNative.load();
  runApp(RedilApp(
    native: native,
    pairStore: SecurePairStore(),
    settingsStore: SecureSettingsStore(),
    deviceName: defaultDeviceName(),
    notificationKeys: SecureNotificationKeyStore(),
    pushTokens: desktop ? const LinkPushTokens() : fcm ?? const NoPushTokens(),
    pushNotes: fcm?.notes ?? const Stream.empty(),
  ));
}
