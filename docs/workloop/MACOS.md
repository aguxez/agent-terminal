# Building the macOS app

Opens in the three-region desktop layout (`1280 × 820`, decision CQ) and scales
down through the tablet and phone layouts as the window narrows (`minSize`
`360 × 600`). On the Mac, with Xcode, Flutter, Rust and zig 0.17 on PATH (the
script fetches the zig 0.15.2 the app's libghostty-vt needs into `target/zig/`):

    scripts/build-macos.sh        # builds the dylibs into target/macos/, then bundles redil.app
    scripts/build-macos.sh run    # builds missing dylibs into target/macos/, then flutter run

Set `AT_REBUILD_NATIVE=1` to force rebuilding `libosewa.dylib`,
`libghostty-vt.dylib` and `libat_bridge.dylib`. Release `.app` builds bundle
the dylibs inside `Contents/Frameworks/`; `run` loads them from `target/macos/`.
It runs unsandboxed and keeps its pairing in the login keychain.

To pair, run `redil pair` (or `redil pair --ssh`) on the host and open or paste
the link it prints on the Mac (the QR code needs a camera): `open 'redil://pair?…'`.
Camera and photo gallery are phone-only.
