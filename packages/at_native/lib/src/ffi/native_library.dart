/// Opens one of the native libraries the app ships, by its base name.
library;

import 'dart:ffi';
import 'dart:io';

/// The folder `scripts/build-macos.sh` builds the macOS dylibs into. A macOS
/// build has no ffiPlugin bundling, so it loads them from where they were
/// built, which this build was told with `--dart-define=AT_NATIVE_DIR=…`.
const _nativeDir = String.fromEnvironment('AT_NATIVE_DIR');

/// The file a platform names `lib<base>`: Android's linker finds the `.so`
/// the APK ships in `lib/<abi>/` by soname, and iOS opens the framework the
/// app embeds in `Frameworks/` (`scripts/build-ios.sh` names them).
/// [operatingSystem] is a [Platform.operatingSystem] value.
String nativeLibraryFile(String base, {String? operatingSystem}) {
  final os = operatingSystem ?? Platform.operatingSystem;
  if (os == 'ios') {
    final framework = switch (base) {
      'osewa' => 'Osewa',
      'ghostty-vt' => 'GhosttyVt',
      'at_bridge' => 'AtBridge',
      _ => throw ArgumentError.value(base, 'base', 'no iOS framework'),
    };
    return '$framework.framework/$framework';
  }
  if (os != 'macos') return 'lib$base.so';
  final file = 'lib$base.dylib';
  if (_nativeDir.isNotEmpty) {
    final defined = '$_nativeDir/$file';
    if (File(defined).existsSync()) return defined;
  }
  // A packaged .app ships the dylibs in Contents/Frameworks/ beside Contents/MacOS/<bin>.
  final bundled = '${File(Platform.resolvedExecutable).parent.parent.path}/Frameworks/$file';
  if (File(bundled).existsSync()) return bundled;
  return _nativeDir.isEmpty ? file : '$_nativeDir/$file';
}

DynamicLibrary openNativeLibrary(String base) => DynamicLibrary.open(nativeLibraryFile(base));
