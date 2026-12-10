/// Picks the native layer: the real one from at_native, or the fake for a desk
/// or a test, then hands it to the app.
library;

import 'dart:io';

import 'package:at_native/at_native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';

import 'app.dart';
import 'diag/desk_diag.dart';
import 'diag/diag_file.dart';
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
      : _loadNative();
  final diag = Platform.isMacOS || Platform.isLinux ? await _deskDiag() : null;
  if (diag != null) _logErrors(diag);
  runApp(RedilApp(
    native: native,
    pairStore: SecurePairStore(),
    settingsStore: SecureSettingsStore(),
    deviceName: defaultDeviceName(),
    notificationKeys: SecureNotificationKeyStore(),
    pushTokens: desktop ? const LinkPushTokens() : fcm ?? const NoPushTokens(),
    pushNotes: fcm?.notes ?? const Stream.empty(),
    diag: diag,
  ));
}

/// A load that fails here leaves a blank screen, so the log has to say why.
AtNative _loadNative() {
  try {
    return AtNative.load();
  } on Object catch (error) {
    debugPrint('app: the native layer did not load: $error');
    rethrow;
  }
}

/// A release build shows no error from build or layout, and one can leave part
/// of the window undrawn until a resize; the log keeps each with its stack.
void _logErrors(DeskDiag diag) {
  final shown = FlutterError.onError;
  FlutterError.onError = (details) {
    diag.note('ERROR ${details.library ?? ''} ${details.context?.toDescription() ?? ''}: '
        '${details.exceptionAsString()}\n${details.stack ?? ''}');
    shown?.call(details);
  };
  final uncaught = PlatformDispatcher.instance.onError;
  PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
    diag.note('ERROR uncaught: $error\n$stack');
    return uncaught?.call(error, stack) ?? false;
  };
}

Future<DeskDiag?> _deskDiag() async {
  try {
    final dir = await getApplicationSupportDirectory();
    return DeskDiag(DiagFile(File('${dir.path}/diag/desk-diag.log')));
  } on FileSystemException catch (error) {
    debugPrint('desk diag: $error');
    return null;
  }
}
