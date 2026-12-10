import 'package:at_native/src/ffi/native_library.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('iOS opens the frameworks scripts/build-ios.sh embeds', () {
    String ios(String base) => nativeLibraryFile(base, operatingSystem: 'ios');
    expect(ios('osewa'), 'Osewa.framework/Osewa');
    expect(ios('ghostty-vt'), 'GhosttyVt.framework/GhosttyVt');
    expect(ios('at_bridge'), 'AtBridge.framework/AtBridge');
  });

  test('Android opens the soname the APK ships', () {
    expect(nativeLibraryFile('osewa', operatingSystem: 'android'), 'libosewa.so');
  });
}
