/// Picks the native layer: the real one from at_native, or the fake for a desk
/// or a test, then hands it to the app.
library;

import 'package:at_native/at_native.dart';
import 'package:flutter/widgets.dart';

import 'app.dart';
import 'native/fake_at_native.dart';
import 'pairing/pair_store.dart';
import 'pairing/pairing_service.dart';
import 'state/settings.dart';

const _useFake = bool.fromEnvironment('AT_FAKE');

/// With AT_FAKE, forwards go to this gateway instead of the paired address, so
/// the app can be driven against a gateway on the dev machine.
const _fakeHost = String.fromEnvironment('AT_FAKE_HOST', defaultValue: '');
const _fakePort = int.fromEnvironment('AT_FAKE_GATEWAY_PORT', defaultValue: 7461);

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  final native = _useFake
      ? FakeAtNative(
          forwardTarget: _fakeHost.isEmpty ? null : (_fakeHost, _fakePort),
        )
      : AtNative.load();
  runApp(AgentTerminalApp(
    native: native,
    pairStore: SecurePairStore(),
    settingsStore: SecureSettingsStore(),
    deviceName: defaultDeviceName(),
  ));
}
