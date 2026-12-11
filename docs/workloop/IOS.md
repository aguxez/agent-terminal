# Building the iOS app

On a Mac with Xcode, Flutter, Rust and zig 0.17 on PATH (the script fetches the
zig 0.15.2 the app's libghostty-vt needs into `target/zig/`), once:

    rustup target add aarch64-apple-ios aarch64-apple-ios-sim

then:

    scripts/build-ios.sh                  # builds the frameworks into target/ios/, then flutter build ios --release
    scripts/build-ios.sh run -d <device>  # builds missing frameworks, then flutter run

The frameworks are `Osewa` (built by osewa's own `build-ios-framework.sh`),
`GhosttyVt` and `AtBridge`, each an `.xcframework` with an arm64 device slice
and an arm64 simulator slice, for iOS 15 up. An Intel Mac's simulator has no
slice. The Runner project embeds and signs them from `target/ios/`, so an Xcode
or `flutter` build fails until the script has run once. Set
`AT_REBUILD_NATIVE=1` to force rebuilding them.

A build for a phone needs a signing team: open `app/ios/Runner.xcworkspace` and
pick one under Runner > Signing & Capabilities.

zig 0.15.2 cannot link libghostty-vt as an iOS dylib with a recent Xcode: the
device SDKs' libSystem lists only arm64e, and the iOS 27 SDK's `math.h` no
longer gives zig's bundled libc++ `INFINITY`. The script lets zig build only
the static `libghostty-vt.a` (its dylib step still fails, and the log is in
`target/ghostty/install/ios-<slice>.log`) and links that into the framework
with Xcode's clang.

A library that does not load leaves a blank screen; the device log says which
(`app: the native layer did not load`).
