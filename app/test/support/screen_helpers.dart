import 'dart:typed_data';

import 'package:agent_terminal/pairing/saved_pairing.dart';
import 'package:flutter/widgets.dart' show Size;
import 'package:flutter_test/flutter_test.dart';

/// A phone-sized window for the test's screen, put back when it ends.
void phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(412, 915);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

SavedPairing pairing(int port) => SavedPairing(
  host: 'devbox',
  addr: '127.0.0.1:7322',
  serverKey: 'k4qDUOVAGX3xoOykwJQ2+Jc+kOuvNuCK+obw4QIrpMA=',
  session: 'pi',
  gatewayPort: port,
  deviceKeyPkcs8: Uint8List.fromList(List<int>.filled(32, 7)),
  devicePublicKey: 'ZmFrZQ==',
  clientId: 'client',
  deviceName: 'Pixel',
  pairedAt: DateTime.now(),
);

Future<void> until(bool Function() done, {int ms = 3000}) async {
  final end = DateTime.now().add(Duration(milliseconds: ms));
  while (!done()) {
    if (DateTime.now().isAfter(end)) throw StateError('condition not met in ${ms}ms');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}
